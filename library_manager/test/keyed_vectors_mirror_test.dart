import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:library_manager/src/services/mirror_api_index.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_model_catalog.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart' show StorageFullException;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/engine_mirror_reader.dart';
import 'support/keyed_github.dart';
import 'support/semantic_fixtures.dart';

/// A drive for the Otzaria whose engine installs keyed vectors by itself, read
/// back by the engine's own rules; and a drive for today's Otzaria, unchanged.
void main() {
  const newApp = '1.0.0+900';
  const oldApp = '0.9.98.3+809';
  final newCommit = 'ab' * 20;
  final oldCommit = 'cd' * 20;
  final catalogUrl = KeyedGithub.catalogUrl(newCommit);

  late Directory temp;
  late String root;
  late String segments;
  late String keyed;
  late KeyedGithub github;

  File drive(String path) => File(p.joinAll([root, ...path.split('/')]));

  /// The library releases the drive lists, newest first.
  Future<void> library(List<int> versions) async {
    for (final v in versions) {
      final db = drive('library/assets/${libraryTagOf(v)}/seforim.db.zst');
      await db.create(recursive: true);
      await db.writeAsBytes([1, 2]);
    }
    await drive('library/releases.json').writeAsString(
      jsonEncode({
        'formatVersion': 1,
        'releases': [
          for (final v in versions)
            {
              'tag': libraryTagOf(v),
              'isPrerelease': false,
              'isDraft': false,
              'publishedAt': '2026-12-01T06:42:31.000Z',
              'assets': [
                {
                  'name': 'seforim.db.zst',
                  'downloadUrl': 'assets/${libraryTagOf(v)}/seforim.db.zst',
                  'size': 2,
                },
              ],
            },
        ],
      }),
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('keyed-mirror-');
    root = p.join(temp.path, 'mirror');
    segments = p.join(root, 'semantic');
    keyed = p.join(root, KeyedMirrorRecord.folderName);
    github = KeyedGithub()
      ..app(newApp, newCommit, catalog: KeyedGithub().model.catalogJson());
  });

  tearDown(() => temp.delete(recursive: true));

  MirrorApiIndexWriter writer() => MirrorApiIndexWriter(mirrorRoot: root);

  Future<List<String>> libraryTags() async => [
    for (final r in (await writer().libraryRepository()).releases) r.tag,
  ];

  SemanticSearchAssets assets({
    int? Function(String)? free,
    List<SemanticCatalogIssue>? issues,
  }) => SemanticSearchAssets(
    httpClient: github.client,
    freeBytesFor: free ?? (_) => null,
    removableProbe: (_) => false,
    writeProbe: (_) async => null,
    onCatalogIssue: (issue) => issues?.add(issue),
  );

  Future<void> sync(
    int version, {
    Set<String> apps = const {newApp},
    int? Function(String)? free,
    void Function(int, int?)? onBytes,
    bool Function()? isCancelled,
  }) async {
    final semantic = assets(free: free);
    try {
      await semantic.syncSets(
        appTags: apps,
        knownApps: {},
        mirrorDir: segments,
        keyedDir: keyed,
        libraryTag: libraryTagOf(version),
        libraryTags: libraryTags,
        onBytesProgress: onBytes,
        isCancelled: isCancelled,
      );
    } finally {
      semantic.dispose();
      await writer().writeAll();
    }
  }

  Future<({bool pending, int? bytes, int? notPublished})> peek(
    int version, {
    Set<String> apps = const {newApp},
  }) async {
    final semantic = assets();
    final pending = await semantic.peekSets(
      appTags: apps,
      knownApps: {},
      mirrorDir: segments,
      keyedDir: keyed,
      libraryTag: libraryTagOf(version),
      libraryTags: libraryTags,
    );
    return (
      pending: pending,
      bytes: semantic.peekedPendingBytes,
      notPublished: semantic.peekedNotPublished,
    );
  }

  List<String> install(int version, {int? installed}) => EngineMirrorReader(
    root,
  ).install(catalogUrl: catalogUrl, version: version, installed: installed);

  /// Without the `.lock` files, which every cleanup here keeps.
  List<String> filesIn(String dir) => [
    if (Directory(dir).existsSync())
      for (final e in Directory(dir).listSync(recursive: true))
        if (e is File && !e.path.endsWith('.lock'))
          p.split(p.relative(e.path, from: dir)).join('/'),
  ]..sort();

  /// The vectors releases the engine sees on the drive.
  List<Object?> vectorsListed() => [
    for (final r in EngineMirrorReader(root).releases)
      if ('${r['tag_name']}'.startsWith('vectors-')) r['tag_name'],
  ];

  group('a keyed base', () {
    test(
      'a first install finds the catalogue, the model, the index parts, '
      'the rotation and the keys (update.rs:832, release_assets.rs:180)',
      () async {
        await library([44]);
        github.base(44);

        await sync(44);

        expect(install(44), [KeyedGithub.baseTag(44)]);
        expect(await MirrorApiIndexWriter.isCurrent(root), isTrue);
        expect(filesIn(segments), isEmpty);
        expect((await peek(44)).pending, isFalse);
      },
    );

    test('is found by the exact library tag only (locator.rs:474)', () async {
      await library([45, 44]);
      github.base(44);

      expect((await peek(45)).notPublished, 45);
      await expectLater(
        sync(45),
        throwsA(isA<SemanticNotPublishedException>()),
      );
      expect(vectorsListed(), isEmpty);
      expect(filesIn(keyed), isEmpty);
    });

    test('the peek counts what the download brings', () async {
      await library([44, 43]);
      github
        ..base(44)
        ..delta(43, 44);

      final offered = await peek(44);
      int? total;
      await sync(44, onBytes: (_, t) => total = t);

      expect(offered.pending, isTrue);
      final small = filesIn(keyed)
          .where((f) => f.endsWith('.manifest.json') || f.startsWith('catalog'))
          .fold(0, (sum, f) => sum + File(p.join(keyed, f)).lengthSync());
      expect(offered.bytes, total! + small);
    });
  });

  group('a keyed delta chain', () {
    test('every step back to the drive\'s oldest library release '
        '(locator.rs:410)', () async {
      await library([45, 44, 43]);
      github
        ..base(45)
        ..delta(44, 45, retrain: true)
        ..delta(43, 44);

      await sync(45);

      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(install(45, installed: 44), [KeyedGithub.deltaTag(45)]);
      expect(install(45, installed: 43), [
        KeyedGithub.deltaTag(44),
        KeyedGithub.deltaTag(45),
      ]);
      expect(install(45, installed: 42), [KeyedGithub.baseTag(45)]);
    });

    test('stops where the drive lists no library release of the step '
        '(locator.rs:440 library_tag_for)', () async {
      await library([45]);
      github
        ..base(45)
        ..delta(44, 45)
        ..delta(43, 44);

      await sync(45);

      expect(install(45, installed: 44), [KeyedGithub.deltaTag(45)]);
      expect(install(45, installed: 43), [KeyedGithub.baseTag(45)]);
      expect(github.downloads.where((f) => f.contains('-v43-v44')), isEmpty);
    });

    test(
      'is cut at half the base, retrains included (update.rs:898)',
      () async {
        await library([45, 44, 43]);
        github
          ..base(45)
          ..delta(44, 45, size: 1000, retrain: true)
          ..delta(43, 44, size: 900);

        await sync(45);

        expect(install(45, installed: 44), [KeyedGithub.deltaTag(45)]);
        expect(install(45, installed: 43), [KeyedGithub.baseTag(45)]);
        expect(filesIn(keyed).where((f) => f.contains('-v43-v44')), isEmpty);
      },
    );

    test('of another identity is left out (locator.rs:457)', () async {
      await library([45, 44]);
      github
        ..base(45)
        ..delta(44, 45, identity: identityB);

      await sync(45);

      expect(install(45, installed: 44), [KeyedGithub.baseTag(45)]);
    });

    test('that does not fit gives way to the base alone', () async {
      await library([45, 44]);
      github.base(45);
      late int needed;
      try {
        await sync(45, free: (_) => 0);
        fail('the sync was not refused');
      } on StorageFullException catch (error) {
        needed = error.neededBytes!;
      }
      expect(filesIn(keyed), isEmpty);
      github.delta(44, 45);

      await sync(45, free: (_) => needed + DiskSpaceProbe.defaultHeadroomBytes);

      expect(install(45, installed: 44), [KeyedGithub.baseTag(45)]);
      expect(filesIn(keyed).where((f) => f.contains('keys.kdelta')), isEmpty);
    });
  });

  group('a missing asset', () {
    for (final name in [
      'keys.olk',
      'keys.oka',
      'otzaria-vectors-aaaaaaaa-v45-base.ivf.rot',
      'otzaria-vectors-aaaaaaaa-v45-base.ivf.faiss.zst.part-001',
    ]) {
      test('in a published base refuses it and keeps the set the drive has: '
          '$name (release_assets.rs:114, locator.rs:800)', () async {
        await library([45, 44]);
        github
          ..base(44)
          ..base(45)
          ..removeAsset(KeyedGithub.baseTag(45), name);
        await sync(44);
        final before = filesIn(keyed);

        await expectLater(sync(45), throwsFormatException);

        expect(filesIn(keyed), before);
        expect(install(44), [KeyedGithub.baseTag(44)]);
      });
    }

    for (final name in ['keys.kdelta', 'keys.okadelta', 'abcd.assign.u16']) {
      test('in a published delta leaves the base: $name', () async {
        await library([45, 44]);
        github
          ..base(45)
          ..delta(44, 45, retrain: true)
          ..removeAsset(KeyedGithub.deltaTag(45), name);

        await sync(45);

        expect(install(45, installed: 44), [KeyedGithub.baseTag(45)]);
      });
    }

    test('of a key file whose notes and digest disagree is refused '
        '(release_assets.rs:129)', () async {
      await library([45]);
      github.base(45);
      final release = github.release(KeyedGithub.baseTag(45));
      final keys = (release['assets']! as List)
          .cast<Map<dynamic, dynamic>>()
          .firstWhere((a) => a['name'] == 'keys.olk');
      keys['digest'] = 'sha256:${'0' * 64}';

      await expectLater(sync(45), throwsFormatException);
    });

    test('lost from the drive drops the release, and the next download '
        'brings it back (ffi.rs:1822)', () async {
      await library([45]);
      github.base(45);
      await sync(45);
      final lost = filesIn(keyed).singleWhere((f) => f.endsWith('keys.olk'));
      File(p.join(keyed, lost)).writeAsBytesSync([1]);

      expect(await MirrorApiIndexWriter.isCurrent(root), isFalse);
      await writer().writeAll();
      expect(install(45), isEmpty);
      expect((await peek(45)).pending, isTrue);

      await sync(45);
      expect(install(45), [KeyedGithub.baseTag(45)]);
    });
  });

  group('an interrupted copy', () {
    test('leaves the set the drive has, then resumes', () async {
      await library([45, 44]);
      github
        ..base(44)
        ..base(45);
      await sync(44);
      final part =
          '${KeyedGithub.library}/releases/download/'
          '${KeyedGithub.baseTag(45)}/keys.olk';
      final whole = github.answers[part]!;
      github.answers[part] = 503;

      await expectLater(sync(45), throwsA(anything));

      expect(install(44), [KeyedGithub.baseTag(44)]);
      expect(install(45), isEmpty);

      github.answers[part] = whole;
      github.requests.clear();
      await sync(45);
      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(install(44), isEmpty);
      expect(filesIn(keyed).where((f) => f.contains('-v44-')), isEmpty);
    });

    test('a cancel writes no record', () async {
      await library([45]);
      github.base(45);
      var asked = 0;

      await expectLater(
        sync(45, isCancelled: () => ++asked > 12),
        throwsA(isA<PatchDownloadCancelled>()),
      );

      expect(KeyedMirrorRecord.load(keyed), isNull);
      expect(vectorsListed(), isEmpty);
    });

    test('a republished release never overwrites the files in use', () async {
      await library([45]);
      github.base(45);
      await sync(45);
      final before = KeyedMirrorRecord.load(keyed)!.releases.single.folder;
      github.base(45, seed: 9);
      final bad =
          '${KeyedGithub.library}/releases/download/'
          '${KeyedGithub.baseTag(45)}/keys.oka';
      final whole = github.answers[bad]!;
      github.answers[bad] = 503;
      await expectLater(sync(45), throwsA(anything));
      expect(install(45), [KeyedGithub.baseTag(45)]);

      github.answers[bad] = whole;
      await sync(45);
      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(filesIn(keyed).where((f) => f.startsWith(before)), isEmpty);
    });
  });

  group('the drive holds an old set', () {
    late FakeVectorsGithub old;

    /// Today's set of the same model, as an earlier download left it.
    Future<void> oldSet(int version) async {
      old = FakeVectorsGithub(model: FixtureModel('k'))..base(version);
      final semantic = SemanticSearchAssets(httpClient: old.client);
      await semantic.sync(
        mirrorDir: segments,
        libraryTag: libraryTagOf(version),
      );
      semantic.dispose();
    }

    test('it gives the model, and goes once the new set is whole', () async {
      await library([45]);
      await oldSet(45);
      await File(p.join(segments, 'x.lock')).writeAsString('');
      github.base(45);
      github.answers['${KeyedGithub.library}/releases/download/'
              '${KeyedGithub.baseTag(45)}/keys.oka'] =
          503;
      final before = filesIn(segments);
      await expectLater(sync(45), throwsA(anything));
      expect(filesIn(segments), before);

      github.base(45);
      await sync(45);

      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(filesIn(segments), isEmpty);
      expect(File(p.join(segments, 'x.lock')).existsSync(), isTrue);
      expect(github.downloads, isNot(contains('model.onnx')));
    });

    test('it stays while another app on the drive reads it', () async {
      await library([45]);
      await oldSet(45);
      github
        ..base(45)
        ..app(oldApp, oldCommit);
      final before = filesIn(segments);

      // The segment set's own servers do not answer here; its failure is
      // reported, and the keyed set comes all the same.
      await expectLater(
        sync(45, apps: {newApp, oldApp}),
        throwsA(isA<SemanticNotPublishedException>()),
      );

      expect(filesIn(segments), before);
      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(
        EngineMirrorReader(root).releases.map((r) => r['tag_name']),
        containsAll([
          'vectors-fake-k-windows-${libraryTagOf(45)}',
          KeyedGithub.baseTag(45),
        ]),
      );
    });
  });

  group('which vectors an app reads', () {
    late FakeVectorsGithub segmentsGithub;
    setUp(() => segmentsGithub = FakeVectorsGithub()..base(45));

    /// The segment set's files and requests, by [apps] on the drive.
    Future<({List<String> files, List<String> requests, String index})> drive45(
      Set<String> apps,
    ) async {
      await library([45]);
      final requests = <String>[];
      final semantic = SemanticSearchAssets(
        httpClient: _Joined(github, segmentsGithub, requests),
        freeBytesFor: (_) => null,
      );
      await semantic.syncSets(
        appTags: apps,
        knownApps: {},
        mirrorDir: segments,
        keyedDir: keyed,
        libraryTag: libraryTagOf(45),
        libraryTags: libraryTags,
      );
      semantic.dispose();
      await writer().writeAll();
      return (
        files: filesIn(root),
        requests: requests,
        index: File(
          p.join(root, MirrorApiIndexWriter.indexFileName),
        ).readAsStringSync(),
      );
    }

    test('today\'s released Otzaria has no catalogue at its build commit: the '
        'drive is the same, byte for byte', () async {
      github.app(oldApp, oldCommit);
      final before = await drive45(const {});
      await Directory(root).delete(recursive: true);

      final after = await drive45({oldApp});

      expect(after.files, before.files);
      expect(after.index, before.index);
      expect(after.files.where((f) => f.contains('keyed')), isEmpty);
      // The files come down in parallel, in no fixed order.
      const steps = 3;
      expect(after.requests.take(2 + steps), [
        KeyedGithub.appUrl(oldApp),
        KeyedGithub.catalogUrl(oldCommit),
        ...before.requests.take(steps),
      ]);
      expect(
        after.requests.skip(2 + steps),
        unorderedEquals(before.requests.skip(steps)),
      );
    });

    test('a build whose catalogue names segment vectors gets them', () async {
      github.app(oldApp, oldCommit, catalog: fixtureModel.catalogJson());

      final drive = await drive45({oldApp});

      expect(drive.files.where((f) => f.contains('keyed')), isEmpty);
      expect(drive.files, contains(endsWith(baseSegmentName(45))));
    });

    test('an app GitHub does not answer for gets today\'s vectors, or what '
        'the drive recorded for it', () async {
      github.answers[KeyedGithub.appUrl(newApp)] = 503;
      final drive = await drive45({newApp});
      expect(drive.files.where((f) => f.contains('keyed')), isEmpty);

      github
        ..app(newApp, newCommit, catalog: github.model.catalogJson())
        ..base(45);
      await sync(45);
      github.answers[KeyedGithub.appUrl(newApp)] = 503;
      expect((await peek(45)).pending, isFalse);
    });

    test('a catalogue this tool cannot read is an error, not old vectors', () {
      github.app(newApp, newCommit, catalog: '{"schemaVersion": 2}');
      expect(sync(45), throwsFormatException);
    });

    test('a live catalogue that turns keyed is not read as segments', () async {
      final live = github.model.catalogJson(revision: 3);
      github.answers[kSemanticCatalogUrl] = utf8.encode(live);
      github.answers[kSemanticSegmentsCatalogUrl] = utf8.encode(
        fixtureModel.catalogJson(revision: 2),
      );
      final store = SemanticCatalogStore(segments, client: github.client);

      final fresh = await store.fetch();
      expect(fresh.outcome, SemanticCatalogRefresh.updated);
      expect(fresh.candidate!.preferred!.isKeyed, isFalse);

      await store.commit(fresh.candidate!);
      expect((await store.fetch()).outcome, SemanticCatalogRefresh.unchanged);
    });
  });
}

/// Today's vectors beside the keyed ones, as GitHub would serve both.
class _Joined extends http.BaseClient {
  _Joined(this._keyed, this._segments, this._requests);

  final KeyedGithub _keyed;
  final FakeVectorsGithub _segments;
  final List<String> _requests;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final url = '${request.url}';
    _requests.add(url);
    return url.contains('/Otzaria/otzaria/') && url != kSemanticCatalogUrl
        ? _keyed.client.send(request)
        : _segments.client.send(request);
  }
}
