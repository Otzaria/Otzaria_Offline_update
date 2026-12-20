import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

/// The smart-search vectors in the mirror API description: a release inside
/// the SeforimLibrary list, which Otzaria reads to update an installed set.
void main() {
  const tag = 'v40-20261201064231';
  const older = 'v39-20261115101010';
  const librarySlug = 'Otzaria/SeforimLibrary';
  const prefix = 'vectors-qa491-windows-';
  const vectorsTag = '$prefix$tag';
  const manifestName = 'otzaria-vectors-0e87cbd9-v40-base.manifest.json';
  const segmentName = 'otzaria-vectors-0e87cbd9-v40-base.oxv.zst';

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

  /// A vectors manifest listing [files]; by default one single segment.
  ({String name, int size, String sha}) putVectors({
    String folderTag = tag,
    String folder = 'vectors',
    String name = manifestName,
    List<Map<String, Object?>>? files,
  }) {
    final segment = put(
      'semantic/$folderTag/$folder/$segmentName',
      utf8.encode('SEGMENT'),
    );
    final bytes = put(
      'semantic/$folderTag/$folder/$name',
      utf8.encode(
        jsonEncode({
          'kind': 'base',
          'toLibraryVersion': 40,
          'libraryReleaseTag': tag,
          'identityDigest': 'a' * 64,
          'segment': {'size': 7},
          'files':
              files ??
              [
                {
                  'file': segmentName,
                  'compression': 'zstd',
                  'size': segment.length,
                  'sha256': hashOf(segment),
                },
              ],
        }),
      ),
    );
    return (name: name, size: bytes.length, sha: hashOf(bytes));
  }

  Map<String, Object?> plan(
    ({String name, int size, String sha}) m, {
    String libraryTag = tag,
    String folder = 'vectors',
  }) => {
    'generation': 'catalog',
    'family': 'windows',
    'kind': 'base',
    'releasePrefix': prefix,
    'libraryTag': libraryTag,
    'libraryVersion': 40,
    'identityDigest': 'a' * 64,
    'vectorsFolder': folder,
    'base': {'name': m.name, 'size': m.size, 'sha256': m.sha},
  };

  void writeSemanticJson(Map<String, Object?> top) => put(
    'semantic/semantic.json',
    utf8.encode(
      jsonEncode({
        ...top,
        'plans': [top],
      }),
    ),
  );

  void fullDrive() {
    writeLibrary([tag, older]);
    writeSemanticJson(plan(putVectors()));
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
    expect([for (final a in assets) a['name']], [manifestName, segmentName]);
    for (final asset in assets) {
      final name = asset['name'] as String;
      final bytes = drive('semantic/$tag/vectors/$name').readAsBytesSync();
      expect(asset['digest'], 'sha256:${hashOf(bytes)}');
      expect(asset['size'], bytes.length);
      expect(asset['state'], 'uploaded');
      expect(asset['browser_download_url'], downloadUrl(vectorsTag, name));
      expect(filesOf()[downloadUrl(vectorsTag, name)], {
        'path': 'semantic/$tag/vectors/$name',
        'size': bytes.length,
        'sha256': hashOf(bytes),
      });
    }
  });

  test(
    'a split set lists every part, and a hashed vectors folder works',
    () async {
      writeLibrary([tag]);
      final folder = 'vectors-${'b' * 64}';
      final parts = [
        for (var i = 0; i < 3; i++)
          (
            name: 'otzaria-vectors-0e87cbd9-v40-base.oxv.zst.part-00$i',
            bytes: put(
              'semantic/$tag/$folder/otzaria-vectors-0e87cbd9-v40-base.oxv.zst.part-00$i',
              utf8.encode('PART$i'),
            ),
          ),
      ];
      final m = putVectors(
        folder: folder,
        files: [
          for (final part in parts)
            {
              'file': part.name,
              'size': part.bytes.length,
              'sha256': hashOf(part.bytes),
            },
        ],
      );
      writeSemanticJson(plan(m, folder: folder));
      await writeAll();

      final names = [
        for (final a in releaseOf(vectorsTag)['assets'] as List)
          (a as Map)['name'],
      ];
      expect(names, [manifestName, for (final part in parts) part.name]);
      for (final part in parts) {
        expect(
          filesOf()[downloadUrl(vectorsTag, part.name)],
          containsPair('path', 'semantic/$tag/$folder/${part.name}'),
        );
      }
    },
  );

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
    writeSemanticJson(plan(putVectors()));
    await writeAll();
    expect(releaseOf(vectorsTag)['prerelease'], isTrue);
    expect(releaseOf(tag)['prerelease'], isTrue);
    expect(releaseOf(older)['prerelease'], isFalse);
  });

  test('no semantic.json: no vectors and no fingerprint', () async {
    writeLibrary([tag]);
    await writeAll();
    expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    expect(readIndex()['source'], isNot(contains('semanticManifest')));
  });

  group('a set that Otzaria could not install is left out whole', () {
    Future<void> expectDropped(String why) async {
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
      expect(filesOf().keys.where((k) => k.contains(vectorsTag)), isEmpty);
      expect(logs.join('\n'), contains(why));
    }

    test('a manifest that does not match semantic.json', () async {
      writeLibrary([tag]);
      final m = putVectors();
      writeSemanticJson(plan((name: m.name, size: m.size, sha: 'c' * 64)));
      await expectDropped('does not match semantic.json');
    });

    test('a missing or truncated segment', () async {
      writeLibrary([tag]);
      writeSemanticJson(plan(putVectors()));
      drive('semantic/$tag/vectors/$segmentName').writeAsStringSync('SEG');
      await expectDropped('missing or not 7 bytes');
    });

    for (final unsafe in [
      '../x.zst',
      r'a\b.zst',
      'a/b.zst',
      'c:x',
      '.hidden',
    ]) {
      test('an unsafe segment name "$unsafe"', () async {
        writeLibrary([tag]);
        writeSemanticJson(
          plan(
            putVectors(
              files: [
                {'file': unsafe, 'size': 1, 'sha256': 'd' * 64},
              ],
            ),
          ),
        );
        await expectDropped('unusable manifest entry');
      });
    }

    test('a name listed twice, or a missing hash', () async {
      writeLibrary([tag]);
      final segment = {'file': segmentName, 'size': 7, 'sha256': 'e' * 64};
      writeSemanticJson(plan(putVectors(files: [segment, segment])));
      await expectDropped('unusable manifest entry');

      logs.clear();
      writeSemanticJson(
        plan(
          putVectors(
            files: [
              {'file': segmentName, 'size': 7},
            ],
          ),
        ),
      );
      await expectDropped('unusable manifest entry');
    });

    group('a manifest the launcher itself would refuse', () {
      Future<void> withManifest(
        void Function(Map<String, Object?> manifest) edit,
        String why,
      ) async {
        writeLibrary([tag]);
        final m = putVectors();
        final file = drive('semantic/$tag/vectors/$manifestName');
        final json =
            jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
        edit(json);
        final bytes = utf8.encode(jsonEncode(json));
        file.writeAsBytesSync(bytes);
        writeSemanticJson(
          plan((name: m.name, size: bytes.length, sha: hashOf(bytes))),
        );
        await expectDropped(why);
      }

      test('a delta', () async {
        await withManifest(
          (m) => m['kind'] = 'delta',
          'differ from semantic.json',
        );
      });
      test('another library version', () async {
        await withManifest(
          (m) => m['toLibraryVersion'] = 39,
          'differ from semantic.json',
        );
      });
      test('another library tag', () async {
        await withManifest(
          (m) => m['libraryReleaseTag'] = older,
          'differ from semantic.json',
        );
      });
      test('no segment size', () async {
        await withManifest(
          (m) => m.remove('segment'),
          'differ from semantic.json',
        );
      });
      test('an identityDigest other than the plan\'s', () async {
        await withManifest(
          (m) => m['identityDigest'] = 'b' * 64,
          'differ from semantic.json',
        );
      });
    });

    test(
      'file names that differ only in case drop the whole release',
      () async {
        writeLibrary([tag]);
        put('semantic/$tag/vectors/Part.zst', utf8.encode('1234567'));
        put('semantic/$tag/vectors/part.zst', utf8.encode('1234567'));
        writeSemanticJson(
          plan(
            putVectors(
              files: [
                {'file': 'Part.zst', 'size': 7, 'sha256': 'e' * 64},
                {'file': 'part.zst', 'size': 7, 'sha256': 'f' * 64},
              ],
            ),
          ),
        );
        await expectDropped('unusable manifest entry');
      },
    );

    test('a tag that is not plain ASCII is logged and left out', () async {
      writeLibrary([tag]);
      final m = putVectors();
      writeSemanticJson(plan(m, libraryTag: 'v40-ספר%20'));
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
      expect(logs.join('\n'), contains('no usable base'));
    });

    test('a library tag Windows would trim', () async {
      const unsafe = 'v40-x.';
      writeLibrary([tag]);
      writeSemanticJson(plan(putVectors(), libraryTag: unsafe));
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    });

    test('its library release is not on the drive', () async {
      writeLibrary([older]);
      writeSemanticJson(plan(putVectors()));
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [older]);
      expect(logs.join('\n'), contains('library release $tag not listed'));
    });
  });

  test('a corrupt semantic.json costs only the vectors', () async {
    writeLibrary([tag]);
    putVectors();
    put('semantic/semantic.json', utf8.encode('{not json'));
    await writeAll();
    expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    expect(
      await MirrorApiIndexWriter.isCurrent(mirror),
      isTrue,
      reason: 'the fingerprint is of the file as it is',
    );
  });

  group('isCurrent', () {
    test('follows semantic.json', () async {
      fullDrive();
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);

      final json = drive('semantic/semantic.json');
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
      writeSemanticJson(plan(putVectors()));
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
