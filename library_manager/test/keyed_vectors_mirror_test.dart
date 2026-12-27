import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
  final catalogApiUrl = KeyedGithub.catalogApiUrl(newCommit);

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
    http.Client? client,
    int? Function(String)? free,
    List<SemanticCatalogIssue>? issues,
    List<String>? log,
  }) => SemanticSearchAssets(
    httpClient: client ?? github.client,
    freeBytesFor: free ?? (_) => null,
    removableProbe: (_) => false,
    writeProbe: (_) async => null,
    onCatalogIssue: (issue) => issues?.add(issue),
    onLog: log?.add,
  );

  Future<void> sync(
    int version, {
    Set<String> apps = const {newApp},
    http.Client? client,
    int? Function(String)? free,
    List<String>? log,
    void Function(int, int?)? onBytes,
    bool Function()? isCancelled,
    Map<String, KeyedApp?>? known,
  }) async {
    final semantic = assets(client: client, free: free, log: log);
    try {
      await semantic.syncSets(
        appTags: apps,
        knownApps: known ?? {},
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
    http.Client? client,
    int? Function(String)? free,
    Map<String, KeyedApp?>? known,
  }) async {
    final semantic = assets(client: client, free: free);
    final pending = await semantic.peekSets(
      appTags: apps,
      knownApps: known ?? {},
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

  group('a model whose address moved', () {
    const movedApp = '1.0.1+901';
    final movedCommit = 'ef' * 20;
    final archived = FixtureModel('k', '-keyed-', 'otzaria-semantic-search');

    setUp(() async {
      await library([44]);
      github
        ..base(44)
        ..app(
          newApp,
          newCommit,
          catalog: archived.catalogJson(),
          from: archived,
        )
        ..app(
          movedApp,
          movedCommit,
          catalog: github.model.catalogJson(revision: 2),
        );
    });

    List<String> installOf(String commit) => EngineMirrorReader(
      root,
    ).install(catalogUrl: KeyedGithub.catalogUrl(commit), version: 44);

    test('is not downloaded again, and answers at the new address', () async {
      await sync(44);
      expect(installOf(newCommit), [KeyedGithub.baseTag(44)]);
      github.requests.clear();

      final offered = await peek(44, apps: {movedApp});
      expect(offered.pending, isTrue);
      expect(offered.bytes, github.model.catalogJson(revision: 2).length);
      await sync(44, apps: {movedApp});

      expect(github.downloads, isNot(contains('model.onnx')));
      expect(installOf(movedCommit), [KeyedGithub.baseTag(44)]);
      expect((await peek(44, apps: {movedApp})).pending, isFalse);
    });

    test('is one file for two apps that name both addresses', () async {
      const apps = {newApp, movedApp};
      final offered = await peek(44, apps: apps);
      int? total;
      await sync(44, apps: apps, onBytes: (_, t) => total = t);

      expect(github.downloads.where((f) => f == 'model.onnx'), hasLength(1));
      final small = filesIn(keyed)
          .where((f) => f.endsWith('.manifest.json') || f.startsWith('catalog'))
          .fold(0, (sum, f) => sum + File(p.join(keyed, f)).lengthSync());
      expect(offered.bytes, total! + small);
      expect(installOf(newCommit), [KeyedGithub.baseTag(44)]);
      expect(installOf(movedCommit), [KeyedGithub.baseTag(44)]);
      expect((await peek(44, apps: apps)).pending, isFalse);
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
      expect(filesIn(keyed).where((f) => f.contains('keys.kdelta')), isEmpty);
    });

    test('is at most eight steps long (update.rs:898)', () async {
      await library([for (var v = 54; v >= 44; v--) v]);
      github.base(54);
      for (var v = 44; v < 54; v++) {
        github.delta(v, v + 1, size: 10);
      }

      await sync(54);

      expect(
        KeyedMirrorRecord.load(keyed)!.releases.map((r) => r.tag).skip(1),
        [for (var v = 54; v > 46; v--) KeyedGithub.deltaTag(v)],
      );
      expect(install(54, installed: 46), hasLength(8));
      expect(install(54, installed: 45), [KeyedGithub.baseTag(54)]);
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

  group('a release that changed after the download', () {
    setUp(() async {
      await library([45, 44]);
      github.base(45);
      await sync(45);
      expect((await peek(45)).pending, isFalse);
    });

    test('a delta published after its base is offered, and arrives', () async {
      github.delta(44, 45);
      final offered = await peek(45);
      github.requests.clear();
      await sync(45);

      expect(offered.pending, isTrue);
      final delta = KeyedMirrorRecord.load(
        keyed,
      )!.releases.singleWhere((r) => r.tag == KeyedGithub.deltaTag(45));
      expect(
        offered.bytes,
        delta.assets.fold<int>(0, (sum, asset) => sum + asset.size),
      );
      expect(github.downloads, isNot(contains('keys.olk')));
      expect(install(45, installed: 44), [KeyedGithub.deltaTag(45)]);
      expect((await peek(45)).pending, isFalse);
    });

    test('a delta the engine would not follow is not offered', () async {
      github.delta(44, 45, identity: identityB);
      expect((await peek(45)).pending, isFalse);
    });

    test('a delta the drive has no room for is not offered', () async {
      github.delta(44, 45);
      expect((await peek(45, free: (_) => 0)).pending, isFalse);
    });

    test('a manifest whose hash only the notes give is offered', () async {
      final tag = KeyedGithub.baseTag(45);
      const name = 'otzaria-vectors-aaaaaaaa-v45-base.manifest.json';
      final url = '${KeyedGithub.library}/releases/download/$tag/$name';
      final other = utf8
          .decode(github.answers[url]! as List<int>)
          .replaceFirst('"nlist":2', '"nlist":3');
      github.replaceAsset(tag, name, utf8.encode(other));
      (github.release(tag)['assets']! as List)
          .cast<Map<dynamic, dynamic>>()
          .firstWhere((a) => a['name'] == name)
          .remove('digest');

      expect((await peek(45)).pending, isTrue);
    });

    test('a key file of the same size is offered', () async {
      github.replaceAsset(
        KeyedGithub.baseTag(45),
        'keys.olk',
        KeyedGithub.bytes(300, 77),
      );
      expect((await peek(45)).pending, isTrue);
      await sync(45);
      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect((await peek(45)).pending, isFalse);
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

    test('of a manifest other than its published SHA-256 is refused', () async {
      await library([45]);
      github.base(45);
      const name = 'otzaria-vectors-aaaaaaaa-v45-base.manifest.json';
      final url =
          '${KeyedGithub.library}/releases/download/'
          '${KeyedGithub.baseTag(45)}/$name';
      final other = utf8
          .decode(github.answers[url]! as List<int>)
          .replaceFirst('"nlist":2', '"nlist":3');
      github.answers[url] = utf8.encode(other);

      await expectLater(sync(45), throwsFormatException);
      expect(filesIn(keyed), isEmpty);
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
    test('keeps the marks of what was verified, as the segment set', () async {
      await library([45]);
      github.base(45);
      await sync(45);

      final release = KeyedMirrorRecord.load(keyed)!.releases.single;
      expect(
        filesIn(keyed),
        containsAll([
          for (final asset in release.assets.skip(1))
            '${release.folder}/${asset.name}.resume',
        ]),
      );
    });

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
    Future<void> oldSet(int version, {int size = 500}) async {
      old = FakeVectorsGithub(model: FixtureModel('k'))
        ..base(version, segmentSize: size);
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

    test('it stays as it is while another app gets no answer', () async {
      await library([45]);
      await oldSet(45);
      github
        ..base(45)
        ..answers[KeyedGithub.appUrl(oldApp)] = 503;
      final before = filesIn(segments);

      await expectLater(sync(45, apps: {newApp, oldApp}), throwsException);

      expect(filesIn(segments), before);
      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(github.requests, isNot(contains(kSemanticCatalogUrl)));
    });

    group('and has no room for a second one:', () {
      int sizeOf(Iterable<String> files) =>
          files.fold(0, (sum, f) => sum + drive('semantic/$f').lengthSync());

      /// A drive with [spare] bytes to use now, and more as files go.
      int? Function(String) room(int spare) {
        int used() => [
          for (final e in Directory(root).listSync(recursive: true))
            if (e is File) e.lengthSync(),
        ].fold(0, (sum, size) => sum + size);
        final before = used();
        return (_) =>
            DiskSpaceProbe.defaultHeadroomBytes + spare + before - used();
      }

      late int needed;
      late int vectors;
      late List<String> before;

      setUp(() async {
        await library([45]);
        await oldSet(45, size: 6000);
        github.base(45);
        before = filesIn(segments);
        vectors = sizeOf(before.where((f) => f.contains('/vectors')));
        needed = await sync(45, free: (_) => 0).then<int>(
          (_) => fail('the sync was not refused'),
          onError: (Object e) => (e as StorageFullException).neededBytes!,
        );
        expect(filesIn(segments), before);
        github.requests.clear();
      });

      test('its vectors go first when that is enough', () async {
        await sync(45, free: room(needed - vectors));

        expect(install(45), [KeyedGithub.baseTag(45)]);
        expect(filesIn(segments), isEmpty);
        expect(github.requests.where((r) => r.contains('model.onnx')), isEmpty);
      });

      test('it stays when that is not enough', () async {
        await expectLater(
          sync(45, free: room(needed - vectors - 1)),
          throwsA(isA<StorageFullException>()),
        );
        expect(filesIn(segments), before);
        expect(filesIn(keyed), isEmpty);
      });

      for (final (why, catalog) in [
        ('reads it', null),
        ('has a catalogue this tool cannot read', '{"schemaVersion": 2}'),
      ]) {
        test('it stays when another app $why', () async {
          github.app(oldApp, oldCommit, catalog: catalog);
          await expectLater(
            sync(45, apps: {newApp, oldApp}, free: room(needed - vectors)),
            throwsA(isA<StorageFullException>()),
          );
          expect(filesIn(segments), before);
        });
      }

      test('a download cut after that resumes with its model', () async {
        final part =
            '${KeyedGithub.library}/releases/download/'
            '${KeyedGithub.baseTag(45)}/keys.oka';
        final whole = github.answers[part]!;
        github.answers[part] = 503;
        final free = room(needed - vectors);
        await expectLater(sync(45, free: free), throwsA(anything));
        expect(vectorsListed(), isEmpty);

        github.answers[part] = whole;
        await sync(45, free: free);

        expect(install(45), [KeyedGithub.baseTag(45)]);
        expect(github.requests.where((r) => r.contains('model.onnx')), isEmpty);
      });
    });
  });

  group('the previous tool read a keyed catalogue as today\'s set', () {
    late FakeVectorsGithub today;
    final requests = <String>[];
    late http.Client both;

    setUp(() async {
      github
        ..app(oldApp, oldCommit)
        ..base(45)
        ..answers[kSemanticCatalogUrl] = utf8.encode(
          github.model.catalogJson(revision: 3),
        )
        ..answers[kSemanticSegmentsCatalogUrl] = utf8.encode(
          FixtureModel('k').catalogJson(revision: 2),
        );
      today = FakeVectorsGithub(model: FixtureModel('k'))..base(45);
      requests.clear();
      both = _Joined(github, today, requests);

      await library([45]);
      const stem = 'otzaria-vectors-aaaaaaaa-v45-base';
      final tag = libraryTagOf(45);
      for (final name in [
        '$stem.manifest.json',
        '$stem.ivf.faiss.zst.part-000',
        '$stem.ivf.faiss.zst.part-001',
      ]) {
        final file = drive('semantic/$tag/vectors/$name');
        await file.create(recursive: true);
        await file.writeAsBytes(
          github.answers['${KeyedGithub.library}/releases/download/'
                  '${KeyedGithub.baseTag(45)}/$name']!
              as List<int>,
        );
      }
      for (final MapEntry(:key, :value) in github.model.bytes.entries) {
        final file = drive('semantic/$tag/${github.model.folder}/$key');
        await file.create(recursive: true);
        await file.writeAsBytes(value);
      }
      final manifest = drive('semantic/$tag/vectors/$stem.manifest.json');
      final plan = {
        'generation': 'catalog',
        'family': 'windows',
        'kind': 'base',
        'releasePrefix': github.model.prefix,
        'libraryTag': tag,
        'libraryVersion': 45,
        'identityDigest': identityA,
        'vectorsFolder': 'vectors',
        'base': {
          'name': '$stem.manifest.json',
          'size': manifest.lengthSync(),
          'sha256': hashOf(manifest.readAsBytesSync()),
        },
      };
      final json = {
        ...plan,
        'plans': [plan],
      };
      await SemanticCatalogStore(segments).commit(
        SemanticModelCatalog.parse(github.model.catalogJson(revision: 3)),
        mirrorManifest: json,
      );
      await drive('semantic/semantic.json').writeAsString(jsonEncode(json));
      await writer().writeAll();
    });

    test('none of it is offered for install or listed', () async {
      final semantic = assets(client: both);
      final status = await semantic.assess(
        mirrorDir: segments,
        dbPath: p.join(temp.path, 'library', 'seforim.db'),
        libraryVersion: 45,
      );
      semantic.dispose();

      expect(status.state, SmartSearchState.needsDriveDownload);
      expect(vectorsListed(), isEmpty);
    });

    test('today\'s app gets its vectors in its place', () async {
      expect((await peek(45, apps: {oldApp}, client: both)).pending, isTrue);

      await sync(45, apps: {oldApp}, client: both);

      final files = filesIn(segments);
      expect(files, contains(endsWith(baseSegmentName(45))));
      expect(files.where((f) => f.contains('.ivf.')), isEmpty);
      expect(
        SemanticCatalogStore(segments).load()!.preferred!.isKeyed,
        isFalse,
      );
      expect(vectorsListed(), ['vectors-fake-k-windows-${libraryTagOf(45)}']);
      expect(requests.where((r) => r.contains('model.onnx')), isEmpty);
      expect((await peek(45, apps: {oldApp}, client: both)).pending, isFalse);
    });

    test('it goes before the new vectors come', () async {
      today.truncated.add(baseSegmentName(45));

      await expectLater(
        sync(45, apps: {oldApp}, client: both),
        throwsA(anything),
      );

      expect(filesIn(segments).where((f) => f.contains('.ivf.')), isEmpty);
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
      await sync(
        45,
        apps: apps,
        client: _Joined(github, segmentsGithub, requests),
      );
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
      expect(after.requests.take(3 + steps), [
        KeyedGithub.appUrl(oldApp),
        KeyedGithub.catalogUrl(oldCommit),
        KeyedGithub.catalogApiUrl(oldCommit),
        ...before.requests.take(steps),
      ]);
      expect(
        after.requests.skip(3 + steps),
        unorderedEquals(before.requests.skip(steps)),
      );
    });

    test('a build whose catalogue names segment vectors gets them', () async {
      github.app(oldApp, oldCommit, catalog: fixtureModel.catalogJson());

      final drive = await drive45({oldApp});

      expect(drive.files.where((f) => f.contains('keyed')), isEmpty);
      expect(drive.files, contains(endsWith(baseSegmentName(45))));
    });

    final page = utf8.encode('<html>blocked</html>');
    final refusal = utf8.encode('{"error":"blocked"}');
    for (final (what, answers) in <(String, Map<String, Object>)>[
      ('an error', {KeyedGithub.appUrl(newApp): 503}),
      ('a rate limit', {KeyedGithub.appUrl(newApp): 403}),
      ('a timeout', {KeyedGithub.appUrl(newApp): TimeoutException('')}),
      ('a filter\'s JSON', {KeyedGithub.appUrl(newApp): refusal}),
      ('an error for its catalogue', {catalogUrl: 503, catalogApiUrl: 503}),
      ('a page for its catalogue', {catalogUrl: page, catalogApiUrl: page}),
      (
        'a filter\'s JSON for its catalogue',
        {catalogUrl: refusal, catalogApiUrl: refusal},
      ),
      (
        'a 404 for its catalogue and an error from the API',
        {catalogUrl: 404, catalogApiUrl: 503},
      ),
      (
        'a 404 for its catalogue and a filter\'s JSON from the API',
        {catalogUrl: 404, catalogApiUrl: refusal},
      ),
    ]) {
      test('an app that gets $what brings and deletes nothing, and the next '
          'download brings its set', () async {
        await library([45]);
        final leftover = drive('semantic/${libraryTagOf(44)}/vectors/a.oxv');
        await leftover.create(recursive: true);
        github.base(45);
        final whole = {...github.answers};
        github.answers.addAll(answers);
        final requests = <String>[];
        final both = _Joined(github, segmentsGithub, requests);

        await expectLater(sync(45, client: both), throwsException);
        await expectLater(peek(45, client: both), throwsException);

        expect(filesIn(keyed), isEmpty);
        expect(filesIn(segments), hasLength(1));
        expect(requests.where((r) => r.contains('SeforimLibrary')), isEmpty);

        github.answers.addAll(whole);
        await sync(45, client: both);

        expect(install(45), [KeyedGithub.baseTag(45)]);
        expect(filesIn(segments), isEmpty);
      });
    }

    for (final (what, answer) in <(String, Object)>[
      ('an error', 503),
      ('a filter\'s refusal', 418),
      ('a filter\'s 404', 404),
      ('a filter\'s page', page),
      ('a filter\'s JSON', refusal),
      ('a timeout', TimeoutException('')),
      ('no connection', const SocketException('refused')),
    ]) {
      test('a catalogue that gets $what is read through the API', () async {
        await library([45]);
        github
          ..app(oldApp, oldCommit)
          ..base(45)
          ..answers[catalogUrl] = answer
          ..answers[KeyedGithub.catalogUrl(oldCommit)] = answer;

        await sync(45);
        expect(install(45), [KeyedGithub.baseTag(45)]);
        expect(filesIn(segments), isEmpty);

        // A build with no catalogue there reads today's vectors.
        final both = _Joined(github, segmentsGithub, []);
        await sync(45, apps: {oldApp}, client: both);
        expect(filesIn(segments), contains(endsWith(baseSegmentName(45))));
      });
    }

    test('a catalogue that came is not asked of the API, and one that is not '
        'there is asked of it once a run', () async {
      await library([45]);
      github
        ..app(oldApp, oldCommit)
        ..base(45);
      final requests = <String>[];
      final both = _Joined(github, segmentsGithub, requests);
      const apps = {newApp, oldApp};
      final known = <String, KeyedApp?>{};

      await peek(45, apps: apps, client: both, known: known);
      await sync(45, apps: apps, client: both, known: known);

      expect(requests.where((r) => r.contains('/Otzaria/otzaria/')), [
        KeyedGithub.appUrl(newApp),
        catalogUrl,
        KeyedGithub.appUrl(oldApp),
        KeyedGithub.catalogUrl(oldCommit),
        KeyedGithub.catalogApiUrl(oldCommit),
        kSemanticCatalogUrl,
        kSemanticCatalogUrl,
      ]);
    });

    for (final answer in <Object>[503, 404, refusal]) {
      test('a cancel does not go on to the API after '
          '${answer is int ? answer : 'a filter\'s JSON'}', () async {
        github.answers[catalogUrl] = answer;

        await expectLater(
          sync(45, isCancelled: () => github.requests.contains(catalogUrl)),
          throwsA(isA<PatchDownloadCancelled>()),
        );

        expect(github.requests.last, catalogUrl);
      });
    }

    test('an unanswered app stops only its own vectors', () async {
      github
        ..app(oldApp, oldCommit)
        ..base(45)
        ..answers[KeyedGithub.appUrl(newApp)] = 503;
      const apps = {oldApp, newApp};
      final both = _Joined(github, segmentsGithub, []);
      await library([45]);

      await expectLater(sync(45, apps: apps, client: both), throwsException);

      final segmentFiles = filesIn(segments);
      expect(segmentFiles, contains(endsWith(baseSegmentName(45))));
      expect(filesIn(keyed), isEmpty);

      github.app(newApp, newCommit, catalog: github.model.catalogJson());
      await sync(45, apps: apps, client: both);

      expect(filesIn(segments), segmentFiles);
      expect(install(45), [KeyedGithub.baseTag(45)]);
    });

    test('offline, an app the drive recorded keeps its set', () async {
      await library([45]);
      github.base(45);
      await sync(45);
      final before = filesIn(keyed);

      github.answers[KeyedGithub.appUrl(newApp)] = 503;
      expect((await peek(45)).pending, isFalse);

      final offline = MockClient((_) => throw const SocketException('offline'));
      await expectLater(sync(45, client: offline), throwsException);
      expect(filesIn(keyed), before);
      expect(install(45), [KeyedGithub.baseTag(45)]);
    });

    test('an app whose release is gone keeps the set the drive recorded, and '
        'with no record gets today\'s vectors', () async {
      await library([45, 44]);
      github
        ..base(44)
        ..base(45);
      await sync(44);
      github.answers[KeyedGithub.appUrl(newApp)] = 404;
      final requests = <String>[];
      final both = _Joined(github, segmentsGithub, requests);
      final known = <String, KeyedApp?>{};

      expect((await peek(45, client: both, known: known)).pending, isTrue);
      await sync(45, client: both, known: known);

      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(filesIn(segments), isEmpty);
      expect(requests, isNot(contains(kSemanticCatalogUrl)));
      expect(
        requests.where((r) => r == KeyedGithub.appUrl(newApp)),
        hasLength(1),
      );

      await Directory(keyed).delete(recursive: true);
      await sync(45, client: both);
      expect(filesIn(segments), contains(endsWith(baseSegmentName(45))));
      expect(filesIn(keyed), isEmpty);
    });

    for (final (what, answers) in <(String, Map<String, Object>)>[
      ('no catalogue', {catalogUrl: 404, catalogApiUrl: 404}),
      (
        'a branch for its build',
        {
          KeyedGithub.appUrl(newApp): utf8.encode(
            jsonEncode({'tag_name': newApp, 'target_commitish': 'dev'}),
          ),
        },
      ),
    ]) {
      test('a recorded app whose release has $what gets today\'s '
          'vectors', () async {
        await library([45]);
        github.base(45);
        await sync(45);
        github.answers.addAll(answers);

        await sync(45, client: _Joined(github, segmentsGithub, []));

        expect(filesIn(segments), contains(endsWith(baseSegmentName(45))));
      });
    }

    test('while an app is unanswered, a recorded set of another model '
        'stays', () async {
      await library([45, 44]);
      github
        ..base(44)
        ..base(45);
      await sync(44);
      const other = 'other/keys.oka';
      await drive('semantic-keyed/$other').create(recursive: true);
      final file = drive('semantic-keyed/${KeyedMirrorRecord.fileName}');
      final json = jsonDecode(file.readAsStringSync()) as Map;
      (json['releases'] as List).add({
        'tag': 'vectors-fake-m-keyed-${libraryTagOf(44)}',
        'libraryTag': libraryTagOf(44),
        'folder': 'other',
        'assets': [
          {'name': 'keys.oka', 'size': 0, 'sha256': hashOf(const [])},
        ],
      });
      (json['apps'] as Map)[oldApp] = KeyedGithub.catalogUrl(oldCommit);
      await file.writeAsString(jsonEncode(json));
      github.answers[KeyedGithub.appUrl(oldApp)] = 503;
      const apps = {newApp, oldApp};

      await expectLater(sync(45, apps: apps), throwsException);

      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(filesIn(keyed), contains(other));
      expect(
        filesIn(keyed),
        isNot(contains(startsWith('${libraryTagOf(44)}-'))),
      );
      expect(KeyedMirrorRecord.load(keyed)!.apps.keys, containsAll(apps));

      github.app(oldApp, newCommit);
      await sync(45, apps: apps);
      expect(filesIn(keyed), isNot(contains(other)));
    });

    test('an unanswered app the drive recorded keeps its keyed vectors, and '
        'one it did not is an error that stops nothing else', () async {
      await library([45, 44]);
      github
        ..base(44)
        ..base(45);
      await sync(44);
      github.answers[KeyedGithub.appUrl(newApp)] = 503;
      github.answers[KeyedGithub.appUrl(oldApp)] = 503;
      final requests = <String>[];

      await expectLater(
        sync(
          45,
          apps: {oldApp, newApp},
          client: _Joined(github, segmentsGithub, requests),
        ),
        throwsA(anything),
      );

      expect(install(45), [KeyedGithub.baseTag(45)]);
      expect(filesIn(segments), isEmpty);
      expect(requests, isNot(contains(kSemanticCatalogUrl)));
    });

    test('a catalogue this tool cannot read is an error, not old vectors, and '
        'the other app gets its own first', () async {
      github
        ..app(newApp, newCommit, catalog: '{"schemaVersion": 2}')
        ..app(oldApp, oldCommit);
      final both = _Joined(github, segmentsGithub, []);
      await expectLater(sync(45, client: both), throwsFormatException);
      expect(filesIn(segments), isEmpty);
      const apps = {newApp, oldApp};
      expect((await peek(45, apps: apps, client: both)).pending, isTrue);

      await expectLater(
        sync(45, apps: apps, client: both),
        throwsFormatException,
      );

      expect(filesIn(segments), contains(endsWith(baseSegmentName(45))));
      await expectLater(
        peek(45, apps: apps, client: both),
        throwsFormatException,
      );
    });

    test('a release that names no commit gets today\'s vectors, and one line '
        'in the log', () async {
      const branch = 'feature/new-search-engine';
      github.answers[KeyedGithub.appUrl(newApp)] = utf8.encode(
        jsonEncode({'tag_name': newApp, 'target_commitish': branch}),
      );
      final requests = <String>[];
      final log = <String>[];

      await sync(
        45,
        client: _Joined(github, segmentsGithub, requests),
        log: log,
      );

      expect(filesIn(segments), contains(endsWith(baseSegmentName(45))));
      expect(requests.where((r) => r.contains('/feature')), isEmpty);
      expect(log, [allOf(contains(newApp), contains(branch))]);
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
    return url.contains('-keyed-') ||
            _keyed.answers.containsKey(url) ||
            url.contains('/Otzaria/otzaria/') && url != kSemanticCatalogUrl
        ? _keyed.client.send(request)
        : _segments.client.send(request);
  }
}
