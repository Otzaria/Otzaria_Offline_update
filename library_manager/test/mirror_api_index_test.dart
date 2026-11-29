import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

void main() {
  late Directory root;
  late String mirror;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mirror-api-test-');
    mirror = p.join(root.path, 'mirror');
    Directory(p.join(mirror, 'library')).createSync(recursive: true);
  });
  tearDown(() => root.deleteSync(recursive: true));

  File asset(String relative, int size) {
    final file = File(p.join(mirror, 'library', relative));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(List.filled(size, 7));
    return file;
  }

  String sha(String c) => List.filled(64, c).join();

  void writeReleases(List<Map<String, Object?>> releases) {
    File(
      p.join(mirror, 'library', 'releases.json'),
    ).writeAsStringSync(jsonEncode({'formatVersion': 1, 'releases': releases}));
  }

  Map<String, Object?> release(
    String tag,
    List<Map<String, Object?>> assets, {
    bool draft = false,
    bool prerelease = false,
    String? publishedAt = '2026-11-01T10:00:00.000Z',
  }) => {
    'tag': tag,
    'isPrerelease': prerelease,
    'isDraft': draft,
    'publishedAt': ?publishedAt,
    'assets': assets,
  };

  Map<String, Object?> entry(
    String tag,
    String name,
    int size, {
    String? digest,
    int? id,
  }) => {
    'name': name,
    'downloadUrl': 'assets/$tag/$name',
    'size': size,
    'id': ?id,
    'digest': ?digest,
  };

  final logs = <String>[];
  setUp(logs.clear);

  Future<void> writeAll() =>
      MirrorApiIndexWriter(mirrorRoot: mirror, onLog: logs.add).writeLibrary();

  File indexFile() => File(p.join(mirror, MirrorApiIndexWriter.indexFileName));

  Map<String, dynamic> readIndex() =>
      jsonDecode(
            File(
              p.join(mirror, MirrorApiIndexWriter.indexFileName),
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  List<dynamic> readReleases() =>
      jsonDecode(
            File(
              p.join(
                mirror,
                'api',
                'Otzaria',
                'SeforimLibrary',
                'releases.json',
              ),
            ).readAsStringSync(),
          )
          as List<dynamic>;

  test('shape, paths and a round trip through the engine parser', () async {
    asset('assets/v2/patch-v1-v2.db.zst', 10);
    asset('assets/v2/patch-v1-v2.db.zst.manifest.json', 5);
    writeReleases([
      release('v2', [
        entry(
          'v2',
          'patch-v1-v2.db.zst',
          10,
          digest: 'sha256:${sha('A')}',
          id: 42,
        ),
        entry('v2', 'patch-v1-v2.db.zst.manifest.json', 5),
      ]),
    ]);

    await writeAll();

    final index = readIndex();
    expect(index['formatVersion'], 1);
    expect(index['repositories'], {
      'Otzaria/SeforimLibrary': {
        'releases': 'api/Otzaria/SeforimLibrary/releases.json',
        'latest': 'v2',
      },
    });
    final files = index['files'] as Map<String, dynamic>;
    const base = 'https://github.com/Otzaria/SeforimLibrary/releases/download';
    final patch = files['$base/v2/patch-v1-v2.db.zst'] as Map<String, dynamic>;
    expect(patch, {
      'path': 'library/assets/v2/patch-v1-v2.db.zst',
      'size': 10,
      'sha256': sha('a'),
    });
    expect(
      (files['$base/v2/patch-v1-v2.db.zst.manifest.json']
              as Map<String, dynamic>)
          .containsKey('sha256'),
      isFalse,
    );

    final parsed = readReleases()
        .cast<Map<String, dynamic>>()
        .map(LibraryRelease.fromJson)
        .single;
    expect(parsed.tag, 'v2');
    expect(parsed.isDraft, isFalse);
    expect(parsed.publishedAt, DateTime.utc(2026, 11, 1, 10));
    final a = parsed.assetByName('patch-v1-v2.db.zst')!;
    expect(a.downloadUrl, '$base/v2/patch-v1-v2.db.zst');
    expect(a.size, 10);
    expect(a.digest, 'sha256:${sha('a')}');
    expect(a.id, 42);
    expect(parsed.deltaManifestAssets, hasLength(1));
    for (final asset in parsed.assets) {
      expect(files.containsKey(asset.downloadUrl), isTrue);
    }
  });

  test('every path is relative, with slashes only', () async {
    asset('assets/v2/a.bin', 3);
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 3)]),
    ]);
    await writeAll();

    for (final value in (readIndex()['files'] as Map).values) {
      final path = (value as Map)['path'] as String;
      expect(path.contains(r'\'), isFalse);
      expect(path.contains(':'), isFalse);
      expect(path.startsWith('/'), isFalse);
      expect(path.split('/'), isNot(contains('..')));
    }
  });

  test('missing, truncated and zero-byte marker files are excluded', () async {
    asset('assets/v2/ok.bin', 4);
    asset('assets/v2/short.bin', 2);
    asset('assets/v2/marker.db.zst', 0);
    writeReleases([
      release('v2', [
        entry('v2', 'ok.bin', 4),
        entry('v2', 'short.bin', 9),
        entry('v2', 'gone.bin', 4),
        entry('v2', 'marker.db.zst', 0),
      ]),
    ]);

    await writeAll();

    final names = [
      for (final a in (readReleases().single as Map)['assets'] as List)
        (a as Map)['name'],
    ];
    expect(names, ['ok.bin']);
    expect((readIndex()['files'] as Map).keys.single, endsWith('/v2/ok.bin'));
  });

  test('unsafe download paths are excluded', () async {
    asset('assets/v2/ok.bin', 4);
    writeReleases([
      release('v2', [
        entry('v2', 'ok.bin', 4),
        {'name': 'x', 'downloadUrl': '../x', 'size': 4},
        {'name': 'y', 'downloadUrl': r'C:\y', 'size': 4},
        {'name': 'z', 'downloadUrl': '/z', 'size': 4},
        {'name': 'u', 'downloadUrl': r'\\server\share\u', 'size': 4},
        {'name': 'w', 'downloadUrl': r'\w', 'size': 4},
        {'name': 's', 'downloadUrl': 'assets/.. /s', 'size': 4},
        {'name': 'd', 'downloadUrl': r'assets\...\d', 'size': 4},
      ]),
    ]);

    await writeAll();

    expect(readIndex()['files'] as Map, hasLength(1));
    for (final name in ['x', 'y', 'z', 'u', 'w', 's', 'd']) {
      expect(logs, contains(contains('v2/$name left out: unsafe path')));
    }
  });

  test('a backslash-separated relative path is kept, with slashes', () async {
    asset('assets/v2/ok.bin', 4);
    writeReleases([
      release('v2', [
        {'name': 'ok.bin', 'downloadUrl': r'assets\v2\ok.bin', 'size': 4},
      ]),
    ]);

    await writeAll();

    expect(
      ((readIndex()['files'] as Map).values.single as Map)['path'],
      'library/assets/v2/ok.bin',
    );
  });

  test('a manifest whose listed patch file is unusable is dropped', () async {
    File(p.join(mirror, 'library', 'assets', 'v2', 'm.db.zst.manifest.json'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'patchFiles': [
            {'file': 'p.db.zst'},
          ],
        }),
      );
    final manifestSize = File(
      p.join(mirror, 'library', 'assets', 'v2', 'm.db.zst.manifest.json'),
    ).lengthSync();
    writeReleases([
      release('v2', [
        entry('v2', 'patch-a.db.zst.manifest.json', manifestSize),
        entry('v2', 'p.db.zst', 8),
      ]),
    ]);
    // Name the manifest so it is recognised as a delta manifest.
    File(
      p.join(mirror, 'library', 'assets', 'v2', 'm.db.zst.manifest.json'),
    ).renameSync(
      p.join(mirror, 'library', 'assets', 'v2', 'patch-a.db.zst.manifest.json'),
    );

    await writeAll();

    expect((readReleases().single as Map)['assets'], isEmpty);
    expect(
      logs,
      contains(contains('patch-a.db.zst.manifest.json left out: its patch')),
    );
  });

  test('a manifest whose patch file is not listed at all is kept', () async {
    final manifest = asset('assets/v2/patch-a.db.zst.manifest.json', 0)
      ..writeAsStringSync(
        jsonEncode({
          'patchFiles': [
            {'file': 'p.db.zst'},
          ],
        }),
      );
    writeReleases([
      release('v2', [
        entry('v2', 'patch-a.db.zst.manifest.json', manifest.lengthSync()),
      ]),
    ]);

    await writeAll();

    expect((readReleases().single as Map)['assets'], hasLength(1));
  });

  test('a size-0 JSON manifest is kept with its size on the drive', () async {
    final manifest = asset('assets/v2/patch-v1-v2.db.zst.manifest.json', 0)
      ..writeAsStringSync(jsonEncode({'patchFiles': <Object>[]}));
    asset('assets/v2/seforim-schema9.db.zst', 0);
    asset('assets/v2/bad.manifest.json', 0).writeAsStringSync('{');
    writeReleases([
      release('v2', [
        entry('v2', 'patch-v1-v2.db.zst.manifest.json', 0),
        entry('v2', 'seforim-schema9.db.zst', 0),
        entry('v2', 'bad.manifest.json', 0),
      ]),
    ]);

    await writeAll();

    final assets = (readReleases().single as Map)['assets'] as List;
    expect(
      [for (final a in assets) (a as Map)['name']],
      ['patch-v1-v2.db.zst.manifest.json'],
    );
    expect((assets.single as Map)['size'], manifest.lengthSync());
    expect(
      ((readIndex()['files'] as Map).values.single as Map)['size'],
      manifest.lengthSync(),
    );
    expect(logs, [
      contains('v2/seforim-schema9.db.zst left out: no recorded size'),
      contains('v2/bad.manifest.json left out: no recorded size'),
    ]);
  });

  test('every dropped asset is logged with its reason', () async {
    asset('assets/v2/short.bin', 2);
    writeReleases([
      release('v2', [entry('v2', 'short.bin', 9), entry('v2', 'gone.bin', 4)]),
    ]);

    await writeAll();

    expect(logs, [
      contains('v2/short.bin left out: 2 bytes, 9 recorded'),
      contains('v2/gone.bin left out: not on the drive'),
    ]);
  });

  test('drafts are left out, newest version first, latest is set', () async {
    for (final tag in ['v2', 'v3', 'v10', 'v11']) {
      asset('assets/$tag/a.bin', 1);
    }
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 1)]),
      release('v11', [entry('v11', 'a.bin', 1)], prerelease: true),
      release('v12', [], draft: true),
      release('v10', [entry('v10', 'a.bin', 1)]),
      release('v3', [entry('v3', 'a.bin', 1)]),
    ]);

    await writeAll();

    expect(
      [for (final r in readReleases()) (r as Map)['tag_name']],
      ['v11', 'v10', 'v3', 'v2'],
    );
    expect((readIndex()['repositories'] as Map)['Otzaria/SeforimLibrary'], {
      'releases': 'api/Otzaria/SeforimLibrary/releases.json',
      'latest': 'v10',
    });
  });

  test(
    'a dropped manifest does not raise the version it is ranked by',
    () async {
      asset('assets/v6/a.bin', 1);
      asset('assets/v5/b.bin', 1);
      writeReleases([
        release('v6', [entry('v6', 'a.bin', 1)]),
        release('v5', [
          entry('v5', 'b.bin', 1),
          entry('v5', 'patch-v4-v7.db.zst.manifest.json', 9),
        ]),
      ]);

      await writeAll();

      expect(
        [for (final r in readReleases()) (r as Map)['tag_name']],
        ['v6', 'v5'],
      );
      expect(
        ((readIndex()['repositories'] as Map).values.single as Map)['latest'],
        'v6',
      );
    },
  );

  test('latest skips a release with nothing usable on the drive', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release('v3', [entry('v3', 'gone.bin', 1)]),
      release('v2', [entry('v2', 'a.bin', 1)]),
    ]);

    await writeAll();

    expect(
      [for (final r in readReleases()) (r as Map)['tag_name']],
      ['v3', 'v2'],
    );
    expect(
      ((readIndex()['repositories'] as Map).values.single as Map)['latest'],
      'v2',
    );
  });

  test('duplicate names and tags: the usable copy wins, once', () async {
    asset('assets/v2/p.db.zst', 8);
    final manifest = asset('assets/v2/patch-v1-v2.db.zst.manifest.json', 0)
      ..writeAsStringSync(
        jsonEncode({
          'patchFiles': [
            {'file': 'p.db.zst'},
          ],
        }),
      );
    final size = manifest.lengthSync();
    writeReleases([
      release('v2', [
        entry('v2', 'p.db.zst', 3),
        entry('v2', 'p.db.zst', 8),
        entry('v2', 'p.db.zst', 8),
        entry('v2', 'patch-v1-v2.db.zst.manifest.json', size),
      ]),
      release('v2', [entry('v2', 'p.db.zst', 8)]),
    ]);

    await writeAll();

    final releases = readReleases();
    expect(releases, hasLength(1));
    expect(
      [for (final a in (releases.single as Map)['assets'] as List) a['name']],
      ['p.db.zst', 'patch-v1-v2.db.zst.manifest.json'],
    );
    expect(
      logs,
      contains(contains('v2/p.db.zst left out: the name is listed')),
    );
    expect(logs, contains(contains('v2/* left out: the tag is listed twice')));
  });

  test('only prereleases: no latest; no date: no date keys', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release(
        'v2',
        [entry('v2', 'a.bin', 1)],
        prerelease: true,
        publishedAt: null,
      ),
    ]);

    await writeAll();

    expect((readIndex()['repositories'] as Map)['Otzaria/SeforimLibrary'], {
      'releases': 'api/Otzaria/SeforimLibrary/releases.json',
    });
    final json = readReleases().single as Map;
    expect(json.containsKey('created_at'), isFalse);
    expect(json.containsKey('published_at'), isFalse);
  });

  test('a tag with special characters is url-encoded', () async {
    const tag = 'v2 beta+1#x';
    final file = File(p.join(mirror, 'library', 'assets', 'safe-tag', 'a.bin'))
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([1, 2]);
    writeReleases([
      release(tag, [
        {
          'name': 'a.bin',
          'downloadUrl': 'assets/safe-tag/a.bin',
          'size': file.lengthSync(),
        },
      ]),
    ]);

    await writeAll();

    final url =
        'https://github.com/Otzaria/SeforimLibrary/releases/download/'
        '${Uri.encodeComponent(tag)}/a.bin';
    expect((readIndex()['files'] as Map).keys.single, url);
    expect(url, contains('v2%20beta%2B1%23x'));
    final asset0 =
        ((readReleases().single as Map)['assets'] as List).single as Map;
    expect(asset0['browser_download_url'], url);
    expect(Uri.decodeComponent(Uri.parse(url).pathSegments[4]), tag);
  });

  test('a new write replaces an old index atomically', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 1)]),
    ]);
    File(
      p.join(mirror, MirrorApiIndexWriter.indexFileName),
    ).writeAsStringSync('old');

    await writeAll();

    expect(readIndex()['formatVersion'], 1);
    expect(
      root
          .listSync(recursive: true)
          .map((e) => p.basename(e.path))
          .where((n) => n.endsWith('.tmp')),
      isEmpty,
    );
  });

  test('no usable releases removes the index and the releases file', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 1)]),
    ]);
    await writeAll();
    File(p.join(mirror, 'library', 'releases.json')).deleteSync();

    await writeAll();

    expect(
      File(p.join(mirror, MirrorApiIndexWriter.indexFileName)).existsSync(),
      isFalse,
    );
    expect(
      File(
        p.join(mirror, 'api', 'Otzaria', 'SeforimLibrary', 'releases.json'),
      ).existsSync(),
      isFalse,
    );
  });

  test('a corrupt releases.json throws and removes the old index', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 1)]),
    ]);
    await writeAll();
    File(p.join(mirror, 'library', 'releases.json')).writeAsStringSync('{');

    await expectLater(writeAll(), throwsA(isA<FormatException>()));
    expect(indexFile().existsSync(), isFalse);
  });

  test('a failed write removes the old index', () async {
    asset('assets/v2/a.bin', 1);
    writeReleases([
      release('v2', [entry('v2', 'a.bin', 1)]),
    ]);
    await writeAll();
    final releasesFile = File(
      p.join(mirror, 'api', 'Otzaria', 'SeforimLibrary', 'releases.json'),
    )..deleteSync();
    Directory(releasesFile.path).createSync();

    await expectLater(writeAll(), throwsA(isA<FileSystemException>()));
    expect(indexFile().existsSync(), isFalse);
  });

  group('isCurrent', () {
    setUp(() {
      asset('assets/v2/a.bin', 1);
      writeReleases([
        release('v2', [entry('v2', 'a.bin', 1)]),
      ]);
    });

    test('records the fingerprint of library/releases.json', () async {
      await writeAll();

      final bytes = File(
        p.join(mirror, 'library', 'releases.json'),
      ).readAsBytesSync();
      expect(readIndex()['source'], {
        'libraryReleases': {
          'size': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
        },
      });
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
    });

    test('is false once releases.json changes, even at equal size', () async {
      await writeAll();
      final releasesFile = File(p.join(mirror, 'library', 'releases.json'));
      final text = releasesFile.readAsStringSync();
      releasesFile.writeAsStringSync(text.replaceFirst('v2', 'v3'));
      expect(releasesFile.lengthSync(), text.length);

      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('is false with no index, a corrupt one, or no source', () async {
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      await writeAll();
      indexFile().writeAsStringSync('{');
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      indexFile().writeAsStringSync(
        jsonEncode({'formatVersion': 1, 'repositories': {}, 'files': {}}),
      );
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('is false once releases.json is gone', () async {
      await writeAll();
      File(p.join(mirror, 'library', 'releases.json')).deleteSync();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });
  });

  test('a missing mirror root is not created', () async {
    final writer = MirrorApiIndexWriter(mirrorRoot: p.join(root.path, 'none'));
    await writer.write([
      const MirrorApiRepository(
        slug: 'Otzaria/SeforimLibrary',
        releases: [
          MirrorApiRelease(
            tag: 'v1',
            prerelease: false,
            publishedAt: null,
            assets: [],
          ),
        ],
      ),
    ]);
    expect(Directory(p.join(root.path, 'none')).existsSync(), isFalse);
  });

  test('a second repository is added without restructuring', () async {
    final writer = MirrorApiIndexWriter(mirrorRoot: mirror);
    await writer.write([
      const MirrorApiRepository(
        slug: 'Otzaria/SeforimLibrary',
        releases: [
          MirrorApiRelease(
            tag: 'v1',
            prerelease: false,
            publishedAt: null,
            assets: [],
          ),
        ],
      ),
      const MirrorApiRepository(
        slug: 'Otzaria/Other',
        releases: [
          MirrorApiRelease(
            tag: 'v9',
            prerelease: true,
            publishedAt: null,
            assets: [],
          ),
        ],
      ),
    ]);
    expect((readIndex()['repositories'] as Map).keys, [
      'Otzaria/SeforimLibrary',
      'Otzaria/Other',
    ]);
  });

  group('LibraryManager.writeMirrorApiIndex', () {
    test(
      'writes, skips when read-only, and logs instead of throwing',
      () async {
        asset('assets/v2/a.bin', 1);
        writeReleases([
          release('v2', [entry('v2', 'a.bin', 1), entry('v2', 'gone.bin', 1)]),
        ]);
        await LibraryManager(
          dataDir: root.path,
          mirrorReadOnly: true,
          onLog: logs.add,
        ).writeMirrorApiIndex();
        expect(
          File(p.join(mirror, MirrorApiIndexWriter.indexFileName)).existsSync(),
          isFalse,
        );

        await LibraryManager(
          dataDir: root.path,
          onLog: logs.add,
        ).writeMirrorApiIndex();
        expect(readIndex()['formatVersion'], 1);
        expect(logs, [contains('v2/gone.bin left out: not on the drive')]);

        File(p.join(mirror, 'library', 'releases.json')).writeAsStringSync('{');
        await LibraryManager(
          dataDir: root.path,
          onLog: logs.add,
        ).writeMirrorApiIndex();
        expect(logs.last, contains('mirror API index not written'));
        expect(logs, hasLength(2));
        expect(
          File(p.join(mirror, MirrorApiIndexWriter.indexFileName)).existsSync(),
          isFalse,
        );
      },
    );
  });
}
