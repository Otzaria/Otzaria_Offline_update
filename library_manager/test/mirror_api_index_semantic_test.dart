import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'support/semantic_fixtures.dart';

/// The smart-search vectors in the mirror API description: a release inside
/// the SeforimLibrary list, which Otzaria reads to install or update its set.
void main() {
  const tag = 'v40-20261201064231';
  const older = 'v39-20261115101010';
  const librarySlug = 'Otzaria/SeforimLibrary';
  const prefix = 'vectors-qa-m-keyed-';
  const vectorsTag = '$prefix$tag';
  const manifestName = 'otzaria-vectors-0e87cbd9-v40-base.manifest.json';
  const indexName = 'otzaria-vectors-0e87cbd9-v40-base.ivf.faiss.zst';
  const folder = '$tag-0123456789ab';
  const recordPath =
      '${KeyedMirrorRecord.folderName}/${KeyedMirrorRecord.fileName}';

  late Directory root;
  late String mirror;
  final logs = <String>[];

  String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

  File drive(String relative) =>
      File(p.joinAll([mirror, ...relative.split('/')]));

  List<int> put(String relative, List<int> bytes) {
    drive(relative)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return bytes;
  }

  void writeLibrary(List<String> tags, {Set<String> prereleases = const {}}) {
    final releases = [
      for (final (i, t) in tags.indexed)
        {
          'tag': t,
          'isPrerelease': prereleases.contains(t),
          'isDraft': false,
          'publishedAt': '2026-12-0${i + 1}T06:42:31.000Z',
          'assets': [
            {
              'name': 'seforim.db.zst',
              'downloadUrl': 'assets/$t/seforim.db.zst',
              'size': 2,
            },
          ],
        },
    ];
    for (final t in tags) {
      put('library/assets/$t/seforim.db.zst', [1, 2]);
    }
    put(
      'library/releases.json',
      utf8.encode(jsonEncode({'formatVersion': 1, 'releases': releases})),
    );
  }

  File onDrive(String name) =>
      drive('${KeyedMirrorRecord.folderName}/$folder/$name');

  void writeRecord(Map<String, Object?> json) =>
      put(recordPath, utf8.encode(jsonEncode(json)));

  /// The release's files, the manifest first, and the record that lists them.
  void putVectors({String libraryTag = tag, String? manifestSha}) {
    final assets = [
      for (final (name, text) in const [
        (manifestName, '{}'),
        ('$indexName.part-000', 'PART-0'),
        ('$indexName.part-001', 'PART-1'),
        ('keys.oka', 'KEYS'),
      ])
        (
          name: name,
          bytes: put(
            '${KeyedMirrorRecord.folderName}/$folder/$name',
            utf8.encode(text),
          ),
        ),
    ];
    writeRecord({
      'formatVersion': 1,
      'apps': <String, String>{},
      'files': <Object>[],
      'releases': [
        {
          'tag': '$prefix$libraryTag',
          'libraryTag': libraryTag,
          'folder': folder,
          'assets': [
            for (final (i, a) in assets.indexed)
              {
                'name': a.name,
                'size': a.bytes.length,
                'sha256': i == 0
                    ? manifestSha ?? hashOf(a.bytes)
                    : hashOf(a.bytes),
              },
          ],
        },
      ],
    });
  }

  Map<String, dynamic> readRecord() =>
      jsonDecode(drive(recordPath).readAsStringSync()) as Map<String, dynamic>;

  void fullDrive() {
    writeLibrary([tag, older]);
    putVectors();
  }

  Future<void> writeAll() =>
      MirrorApiIndexWriter(mirrorRoot: mirror, onLog: logs.add).writeAll();

  Map<String, dynamic> readIndex() =>
      jsonDecode(drive(MirrorApiIndexWriter.indexFileName).readAsStringSync())
          as Map<String, dynamic>;

  List<Map<String, dynamic>> libraryReleases() =>
      (jsonDecode(
                drive(
                  MirrorApiIndexWriter.releasesPathOf(librarySlug),
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();

  Map<String, dynamic> releaseOf(String t) =>
      libraryReleases().singleWhere((r) => r['tag_name'] == t);

  Map<String, dynamic> filesOf() =>
      readIndex()['files'] as Map<String, dynamic>;

  String downloadUrl(String t, String name) =>
      'https://github.com/$librarySlug/releases/download/$t/$name';

  setUp(() {
    logs.clear();
    root = Directory.systemTemp.createTempSync('mirror-api-semantic-');
    mirror = p.join(root.path, 'mirror');
    Directory(mirror).createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('vectors join SeforimLibrary, right after their library', () async {
    fullDrive();
    await writeAll();

    final repositories = readIndex()['repositories'] as Map<String, dynamic>;
    expect(
      repositories.keys.where((k) => k.toLowerCase().contains('vector')),
      isEmpty,
    );
    expect(repositories[librarySlug], {
      'releases': MirrorApiIndexWriter.releasesPathOf(librarySlug),
      'latest': tag,
    });
    expect(
      [for (final r in libraryReleases()) r['tag_name']],
      [tag, vectorsTag, older],
    );

    final release = releaseOf(vectorsTag);
    expect(release['draft'], isFalse);
    expect(release['prerelease'], isFalse);
    final assets = (release['assets'] as List).cast<Map<String, dynamic>>();
    expect(
      [for (final a in assets) a['name']],
      [manifestName, '$indexName.part-000', '$indexName.part-001', 'keys.oka'],
    );
    for (final asset in assets) {
      final name = asset['name'] as String;
      final bytes = onDrive(name).readAsBytesSync();
      expect(asset['digest'], 'sha256:${hashOf(bytes)}');
      expect(asset['size'], bytes.length);
      expect(asset['state'], 'uploaded');
      expect(asset['browser_download_url'], downloadUrl(vectorsTag, name));
      expect(filesOf()[downloadUrl(vectorsTag, name)], {
        'path': '${KeyedMirrorRecord.folderName}/$folder/$name',
        'size': bytes.length,
        'sha256': hashOf(bytes),
      });
    }
  });

  test('the vectors release is dated like a real one', () async {
    fullDrive();
    await writeAll();
    final release = releaseOf(vectorsTag);
    expect(release['published_at'], releaseOf(tag)['published_at']);
    expect(release['created_at'], release['published_at']);
    for (final a in (release['assets'] as List).cast<Map>()) {
      expect(a['id'], isA<int>());
      expect(a['updated_at'], release['published_at']);
    }
  });

  test('a prerelease library makes its vectors a prerelease too', () async {
    writeLibrary([tag, older], prereleases: {tag});
    putVectors();
    await writeAll();
    expect(releaseOf(vectorsTag)['prerelease'], isTrue);
    expect(releaseOf(tag)['prerelease'], isTrue);
    expect(releaseOf(older)['prerelease'], isFalse);
  });

  test('no record: no vectors and no fingerprint', () async {
    writeLibrary([tag]);
    await writeAll();
    expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    expect(readIndex()['source'], isNot(contains('keyedVectors')));
  });

  test('the set an earlier version of the tool left is not listed', () async {
    writeLibrary([tag]);
    await leaveSegmentsSet(p.join(mirror, 'semantic'), 40);
    await writeAll();
    expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    expect(filesOf().values.map((f) => (f as Map)['path']), [
      'library/assets/$tag/seforim.db.zst',
    ]);
  });

  group('a set that Otzaria could not install is left out whole', () {
    Future<void> expectDropped(String why) async {
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
      expect(filesOf().keys.where((k) => k.contains(vectorsTag)), isEmpty);
      expect(logs.join('\n'), contains(why));
    }

    test('a manifest that does not match the record', () async {
      writeLibrary([tag]);
      putVectors(manifestSha: 'c' * 64);
      await expectDropped('does not match the record');
    });

    test('a missing or truncated part', () async {
      writeLibrary([tag]);
      putVectors();
      onDrive('$indexName.part-001').writeAsStringSync('PAR');
      await expectDropped('missing or not 6 bytes');
      onDrive('$indexName.part-001').deleteSync();
      await expectDropped('missing or not 6 bytes');
    });

    for (final unsafe in [
      '../x.zst',
      r'a\b.zst',
      'a/b.zst',
      'c:x',
      '.hidden',
    ]) {
      test('an unsafe file name "$unsafe"', () async {
        writeLibrary([tag]);
        putVectors();
        final json = readRecord();
        final release = (json['releases'] as List).single as Map;
        ((release['assets'] as List)[1] as Map)['name'] = unsafe;
        writeRecord(json);
        await expectDropped('left out');
      });
    }

    test('its library release is not on the drive', () async {
      writeLibrary([older]);
      putVectors();
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [older]);
      expect(logs.join('\n'), contains('library release $tag not listed'));
    });
  });

  test('a corrupt record costs only the vectors', () async {
    writeLibrary([tag]);
    putVectors();
    put(recordPath, utf8.encode('{not json'));
    await writeAll();
    expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    expect(
      await MirrorApiIndexWriter.isCurrent(mirror),
      isTrue,
      reason: 'the fingerprint is of the file as it is',
    );
  });

  group('isCurrent', () {
    test('follows the record', () async {
      fullDrive();
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);

      final json = drive(recordPath);
      json.writeAsStringSync('${json.readAsStringSync()} ');
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);

      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      json.deleteSync();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('an index from before the vectors is stale once they come', () async {
      writeLibrary([tag]);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      putVectors();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });
  });

  test('the offline library discovery ignores the vectors releases', () async {
    fullDrive();
    await writeAll();
    final all = [for (final r in libraryReleases()) LibraryRelease.fromJson(r)];
    final vectors = all.where((r) => r.tag.startsWith('vectors-')).toList();
    expect(vectors, hasLength(1));
    for (final release in vectors) {
      expect(release.deltaManifestAssets, isEmpty);
      expect(release.fullDbAssetFor(maxSchemaVersion: 99), isNull);
      expect(release.unsupportedFullDbSchemaFor(maxSchemaVersion: 0), isNull);
    }
    final withVectors = OfflineLibraryUpdateDiscovery.latestOnlineRelease(
      all,
      allowPrerelease: false,
      supportedDbSchemaVersion: kSupportedDbSchemaVersion,
    );
    final without = OfflineLibraryUpdateDiscovery.latestOnlineRelease(
      all.where((r) => !vectors.contains(r)).toList(),
      allowPrerelease: false,
      supportedDbSchemaVersion: kSupportedDbSchemaVersion,
    );
    expect(withVectors?.tag, tag);
    expect(withVectors?.tag, without?.tag);
    expect(withVectors?.version, without?.version);
  });
}
