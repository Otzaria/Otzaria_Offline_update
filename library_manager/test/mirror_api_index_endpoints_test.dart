import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;

/// What Otzaria's reader relies on, one endpoint at a time: each test fails
/// when the writer's rule for it is removed.
void main() {
  const tag = 'v40-20261201064231';
  const slug = MirrorApiIndexWriter.libraryRepositorySlug;
  late Directory root;
  late String mirror;
  final logs = <String>[];

  File drive(String relative) =>
      File(p.joinAll([mirror, ...relative.split('/')]));

  List<int> put(String relative, List<int> bytes) {
    drive(relative)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return bytes;
  }

  void writeLibrary(List<Map<String, Object?>> assets, {String t = tag}) {
    put(
      'library/releases.json',
      utf8.encode(
        jsonEncode({
          'formatVersion': 1,
          'releases': [
            {
              'tag': t,
              'isPrerelease': false,
              'isDraft': false,
              'publishedAt': '2026-12-01T06:42:31.000Z',
              'assets': assets,
            },
          ],
        }),
      ),
    );
  }

  Map<String, Object?> asset(String name, int size, {String? digest}) => {
    'name': name,
    'downloadUrl': 'assets/$tag/$name',
    'size': size,
    'digest': ?digest,
  };

  MirrorApiIndexWriter writer() =>
      MirrorApiIndexWriter(mirrorRoot: mirror, onLog: logs.add);

  Future<void> writeAll() => writer().writeAll();

  List<Map<String, dynamic>> libraryReleases() =>
      (jsonDecode(
                drive(
                  MirrorApiIndexWriter.releasesPathOf(slug),
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();

  Map<String, dynamic> index() =>
      jsonDecode(drive(MirrorApiIndexWriter.indexFileName).readAsStringSync())
          as Map<String, dynamic>;

  List<String> names() => [
    for (final r in libraryReleases())
      for (final a in r['assets'] as List) (a as Map)['name'] as String,
  ];

  setUp(() {
    logs.clear();
    root = Directory.systemTemp.createTempSync('mirror-api-endpoints-');
    mirror = p.join(root.path, 'mirror');
    Directory(mirror).createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  group('digests and sizes', () {
    test(
      'an upper-case digest is written in lower case, with the size',
      () async {
        final bytes = put('library/assets/$tag/a.bin', [1, 2, 3]);
        final hash = sha256.convert(bytes).toString();
        writeLibrary([
          asset('a.bin', 3, digest: 'sha256:${hash.toUpperCase()}'),
        ]);
        await writeAll();

        final entry =
            (libraryReleases().single['assets'] as List).single as Map;
        expect(entry['digest'], 'sha256:$hash');
        expect(entry['size'], 3);
      },
    );

    test(
      'a zero-byte file is not offered, and a short one is not either',
      () async {
        put('library/assets/$tag/zero.bin', []);
        put('library/assets/$tag/short.bin', [1]);
        put('library/assets/$tag/ok.bin', [1, 2]);
        writeLibrary([
          asset('zero.bin', 0),
          asset('short.bin', 2),
          asset('ok.bin', 2),
        ]);
        await writeAll();
        expect(names(), ['ok.bin']);
      },
    );
  });

  group('asset names', () {
    test('names differing only in case are not both listed', () async {
      put('library/assets/$tag/A.bin', [1]);
      put('library/assets/$tag/a.bin', [2]);
      writeLibrary([asset('A.bin', 1), asset('a.bin', 1)]);
      await writeAll();
      expect(names(), ['A.bin']);
      expect(logs.join(), contains('another case'));
    });

    test('a name that is not a plain file name is not listed', () async {
      put('library/assets/$tag/real.bin', [1]);
      writeLibrary([
        for (final name in ['x.', 'a b ', '..', r'a\b', 'c:d'])
          {...asset(name, 1), 'downloadUrl': 'assets/$tag/real.bin'},
        asset('real.bin', 1),
      ]);
      await writeAll();
      expect(names(), ['real.bin']);
    });

    test('a Hebrew name is kept and its URL is percent-encoded', () async {
      put('library/assets/$tag/ספר.bin', [1]);
      writeLibrary([asset('ספר.bin', 1)]);
      await writeAll();
      expect(names(), ['ספר.bin']);
      expect(
        (index()['files'] as Map).keys.single,
        endsWith('/${Uri.encodeComponent('ספר.bin')}'),
      );
    });
  });

  group('a link at any level of the path', () {
    for (final relative in [
      'api',
      'api/Otzaria',
      'api/Otzaria/SeforimLibrary',
    ]) {
      test(
        'a linked API directory is neither written nor swept: $relative',
        () async {
          put('library/assets/$tag/a.bin', [1]);
          writeLibrary([asset('a.bin', 1)]);
          final outside = Directory(p.join(root.path, 'api-outside'))
            ..createSync();
          final keep = File(p.join(outside.path, 'releases.json.crash.tmp'))
            ..writeAsStringSync('keep');
          final link = p.joinAll([mirror, ...relative.split('/')]);
          Directory(p.dirname(link)).createSync(recursive: true);
          Link(link).createSync(outside.path);

          await expectLater(writeAll(), throwsA(isA<FileSystemException>()));
          expect(keep.readAsStringSync(), 'keep');
          expect(outside.listSync().map((e) => p.basename(e.path)), [
            'releases.json.crash.tmp',
          ]);
          expect(
            drive(MirrorApiIndexWriter.indexFileName).existsSync(),
            isFalse,
          );
        },
        skip: Platform.isWindows ? 'needs symlink rights' : null,
      );
    }

    test('a linked assets directory offers nothing under it', () async {
      final outside = Directory(p.join(root.path, 'outside', tag))
        ..createSync(recursive: true);
      File(p.join(outside.path, 'a.bin')).writeAsBytesSync([1]);
      Directory(p.join(mirror, 'library')).createSync(recursive: true);
      Link(
        p.join(mirror, 'library', 'assets'),
      ).createSync(p.join(root.path, 'outside'));
      writeLibrary([asset('a.bin', 1)]);
      await writeAll();
      expect(names(), isEmpty);
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);

    test('a linked companions directory leaves the companions out', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      final outside = Directory(p.join(root.path, 'elsewhere'))..createSync();
      File(p.join(outside.path, 'lexical.db')).writeAsBytesSync([1, 2]);
      File(p.join(outside.path, 'companions.json')).writeAsStringSync(
        jsonEncode({
          'formatVersion': 1,
          'dictionary': {'fileName': 'lexical.db', 'size': 2, 'tag': 'd1'},
        }),
      );
      Link(p.join(mirror, 'companions')).createSync(outside.path);
      await writeAll();
      expect(
        index()['repositories'].keys,
        isNot(contains(MirrorApiIndexWriter.dictionaryRepositorySlug)),
      );
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);

    test(
      'a linked library directory is not read, and leaves no index',
      () async {
        final outside = Directory(p.join(root.path, 'lib-outside'))
          ..createSync();
        File(
          p.join(outside.path, 'releases.json'),
        ).writeAsStringSync(jsonEncode({'formatVersion': 1, 'releases': []}));
        Link(p.join(mirror, 'library')).createSync(outside.path);
        await expectLater(writeAll(), throwsA(isA<FileSystemException>()));
        expect(drive(MirrorApiIndexWriter.indexFileName).existsSync(), isFalse);
      },
      skip: Platform.isWindows ? 'needs symlink rights' : null,
    );
  });

  group('the index goes stale with the files it lists', () {
    Future<void> current() async {
      put('library/assets/$tag/a.bin', [1, 2]);
      writeLibrary([asset('a.bin', 2)]);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
    }

    test('a deleted asset', () async {
      await current();
      drive('library/assets/$tag/a.bin').deleteSync();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('a truncated asset', () async {
      await current();
      drive('library/assets/$tag/a.bin').writeAsBytesSync([1]);
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    for (final broken in ['[broken]', '[0]']) {
      test(
        'a releases list that the reader rejects is stale: $broken',
        () async {
          await current();
          drive(
            MirrorApiIndexWriter.releasesPathOf(slug),
          ).writeAsStringSync(broken);
          expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
          await writeAll();
          expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
        },
      );
    }

    test('an indexed path outside the mirror is stale', () async {
      await current();
      final json = index();
      final entry = (json['files'] as Map).values.first as Map;
      File(p.join(root.path, 'outside.bin')).writeAsBytesSync([1, 2]);
      entry['path'] = '../outside.bin';
      drive(
        MirrorApiIndexWriter.indexFileName,
      ).writeAsStringSync(jsonEncode(json));
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('a linked index is stale even if its target is current', () async {
      await current();
      final file = drive(MirrorApiIndexWriter.indexFileName);
      final outside = file.renameSync(p.join(root.path, 'index-outside.json'));
      Link(file.path).createSync(outside.path);
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);

    test('an asset replaced by a link', () async {
      await current();
      final target = File(p.join(root.path, 't.bin'))..writeAsBytesSync([1, 2]);
      drive('library/assets/$tag/a.bin').deleteSync();
      Link(
        p.join(mirror, 'library', 'assets', tag, 'a.bin'),
      ).createSync(target.path);
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);
  });

  test('reserved and unsafe names are not published', () async {
    put('library/assets/$tag/real.bin', [1]);
    writeLibrary([
      for (final name in [
        'CON.txt',
        'nul',
        'Com1.bin',
        'a<b',
        'x|y',
        'q?',
        'star*',
        'ctl\u0001',
        ' lead',
      ])
        {...asset(name, 1), 'downloadUrl': 'assets/$tag/real.bin'},
      asset('real.bin', 1),
    ]);
    await writeAll();
    expect(names(), ['real.bin']);
  });

  test('a companion without a digest gets the hash of its file', () async {
    put('library/assets/$tag/a.bin', [1]);
    writeLibrary([asset('a.bin', 1)]);
    final cat = put('companions/otzar-HB_catalog.db.zst', [5, 6, 7]);
    put(
      'companions/companions.json',
      utf8.encode(
        jsonEncode({
          'formatVersion': 1,
          'catalog': {
            'fileName': 'otzar-HB_catalog.db.zst',
            'size': 3,
            'version': 55,
            'compressed': true,
          },
        }),
      ),
    );
    await writeAll();
    final release =
        (jsonDecode(
                      drive(
                        MirrorApiIndexWriter.releasesPathOf(
                          MirrorApiIndexWriter.catalogRepositorySlug,
                        ),
                      ).readAsStringSync(),
                    )
                    as List)
                .single
            as Map;
    final entry = (release['assets'] as List).cast<Map>().firstWhere(
      (a) => a['name'] == 'otzar-HB_catalog.db.zst',
    );
    expect(entry['digest'], 'sha256:${sha256.convert(cat)}');
  });

  group('the releases files go stale like the other listed files', () {
    Future<String> current() async {
      put('library/assets/$tag/a.bin', [1, 2]);
      writeLibrary([asset('a.bin', 2)]);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      return MirrorApiIndexWriter.releasesPathOf(slug);
    }

    test('deleted', () async {
      drive(await current()).deleteSync();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('overwritten with garbage', () async {
      drive(await current()).writeAsStringSync('not json at all');
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('cut in the middle', () async {
      final path = await current();
      final text = drive(path).readAsStringSync();
      drive(path).writeAsStringSync(text.substring(0, text.length ~/ 2));
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });
  });

  group('a field of the wrong type in an optional source', () {
    for (final (name, json) in [
      ('exportedAt', {'exportedAt': 5}),
      (
        'fileName',
        {
          'dictionary': {'fileName': 7, 'size': 1},
        },
      ),
      (
        'size',
        {
          'dictionary': {'fileName': 'x', 'size': '9'},
        },
      ),
      (
        'history asset size',
        {
          'dictionary': {
            'fileName': 'x',
            'size': 1,
            'history': [
              {
                'tag': 't',
                'assets': [
                  {'name': 'a', 'size': 'big'},
                ],
              },
            ],
          },
        },
      ),
    ]) {
      test('companions.json: $name leaves the companions out only', () async {
        put('library/assets/$tag/a.bin', [1]);
        writeLibrary([asset('a.bin', 1)]);
        put('companions/companions.json', utf8.encode(jsonEncode(json)));
        await writeAll();
        expect(names(), ['a.bin']);
        expect(index()['repositories'].keys, [
          slug,
        ], reason: 'the index survives and describes the library');
        expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      });
    }

    for (final (name, json) in [
      ('tag and version', {'libraryTag': 5, 'libraryVersion': 'x'}),
      ('plans', {'libraryTag': tag, 'libraryVersion': 40, 'plans': 'no'}),
      (
        'plan fields',
        {
          'libraryTag': tag,
          'libraryVersion': 40,
          'plans': [
            {'generation': 3, 'base': 7, 'releasePrefix': []},
          ],
        },
      ),
    ]) {
      test('semantic.json: $name leaves the vectors out only', () async {
        put('library/assets/$tag/a.bin', [1]);
        writeLibrary([asset('a.bin', 1)]);
        put('semantic/semantic.json', utf8.encode(jsonEncode(json)));
        await writeAll();
        expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
        expect(index()['repositories'], contains(slug));
        expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      });
    }

    test('semantic.json: a list instead of an object is left out', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      put('semantic/semantic.json', utf8.encode('[1, 2]'));
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
      expect(index()['source'], isNot(contains('semanticManifest')));
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
    });
  });

  test(
    'a delta manifest listing the dropped case twin is dropped too',
    () async {
      put('library/assets/$tag/Patch.zst', [1]);
      put('library/assets/$tag/patch.zst', [2]);
      final manifest = put(
        'library/assets/$tag/patch-a.db.zst.manifest.json',
        utf8.encode(
          jsonEncode({
            'patchFiles': [
              {'file': 'patch.zst'},
            ],
          }),
        ),
      );
      writeLibrary([
        asset('Patch.zst', 1),
        asset('patch.zst', 1),
        asset('patch-a.db.zst.manifest.json', manifest.length),
      ]);
      await writeAll();
      expect(names(), ['Patch.zst']);
    },
  );

  test('a delete queued after a write waits for it', () async {
    put('library/assets/$tag/a.bin', [1]);
    writeLibrary([asset('a.bin', 1)]);
    final write = writeAll();
    final delete = writer().invalidate();
    await Future.wait([write, delete]);
    expect(drive(MirrorApiIndexWriter.indexFileName).existsSync(), isFalse);
  });

  group('removing the old index', () {
    Future<void> oldIndex() async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      await writeAll();
    }

    test('one that cannot be deleted is overwritten, not left stale', () async {
      await oldIndex();
      final stuck = MirrorApiIndexWriter(
        mirrorRoot: mirror,
        deleteFile: (_) async => throw const FileSystemException('locked'),
      );
      await stuck.invalidate();
      expect(
        drive(MirrorApiIndexWriter.indexFileName).readAsStringSync(),
        '{}',
      );
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    });

    test('a drive that takes neither stops the run', () async {
      Directory(
        p.join(mirror, MirrorApiIndexWriter.indexFileName, 'x'),
      ).createSync(recursive: true);
      await expectLater(
        MirrorApiIndexWriter(mirrorRoot: mirror).invalidate(),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('temporary files a crash left behind are swept', () async {
      await oldIndex();
      final left = [
        '${MirrorApiIndexWriter.indexFileName}.123.tmp',
        'api/Otzaria/SeforimLibrary/releases.json.abc.tmp',
        'api/Otzaria/otzar-HB_catalog/version.txt.9.tmp',
      ];
      for (final path in left) {
        put(path, [1]);
      }
      put('library/assets/$tag/other.tmp', [1]);
      await writeAll();
      for (final path in left) {
        expect(drive(path).existsSync(), isFalse, reason: path);
      }
      expect(drive('library/assets/$tag/other.tmp').existsSync(), isTrue);
    });
  });

  group('links and size limits', () {
    test('an asset that is a symlink is not offered', () async {
      final target = File(p.join(root.path, 'outside.bin'))
        ..writeAsBytesSync([1, 2]);
      Link(p.join(mirror, 'library', 'assets', tag, 'link.bin'))
        ..parent.createSync(recursive: true)
        ..createSync(target.path);
      put('library/assets/$tag/real.bin', [1, 2]);
      writeLibrary([asset('link.bin', 2), asset('real.bin', 2)]);
      await writeAll();
      expect(names(), ['real.bin']);
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);

    test(
      'a releases.json that is too large fails and leaves no index',
      () async {
        put('library/releases.json', List.filled(17 * 1024 * 1024, 0x20));
        await expectLater(writeAll(), throwsA(isA<FileSystemException>()));
        expect(drive(MirrorApiIndexWriter.indexFileName).existsSync(), isFalse);
      },
    );

    test('a releases.json that is a symlink is not read', () async {
      writeLibrary([]);
      final real = File(p.join(root.path, 'real.json'))
        ..writeAsBytesSync(drive('library/releases.json').readAsBytesSync());
      drive('library/releases.json').deleteSync();
      Link(p.join(mirror, 'library', 'releases.json')).createSync(real.path);
      await expectLater(writeAll(), throwsA(isA<FileSystemException>()));
    }, skip: Platform.isWindows ? 'needs symlink rights' : null);

    test(
      'a companions.json that is too large costs only the companions',
      () async {
        put('library/assets/$tag/a.bin', [1]);
        writeLibrary([asset('a.bin', 1)]);
        put('companions/companions.json', List.filled(17 * 1024 * 1024, 0x20));
        await writeAll();
        expect(names(), ['a.bin']);
        expect(index()['source'], isNot(contains('companionsManifest')));
      },
    );

    test('a semantic.json that is too large costs only the vectors', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      put('semantic/semantic.json', List.filled(17 * 1024 * 1024, 0x20));
      await writeAll();
      expect([for (final r in libraryReleases()) r['tag_name']], [tag]);
    });
  });

  group('consistency of the files', () {
    test('a repeated run writes the same bytes', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      await writeAll();
      final first = drive(MirrorApiIndexWriter.indexFileName).readAsBytesSync();
      final releases = drive(
        MirrorApiIndexWriter.releasesPathOf(slug),
      ).readAsBytesSync();
      await writeAll();
      expect(
        drive(MirrorApiIndexWriter.indexFileName).readAsBytesSync(),
        first,
      );
      expect(
        drive(MirrorApiIndexWriter.releasesPathOf(slug)).readAsBytesSync(),
        releases,
      );
    });

    test('two runs at once leave one valid, current index', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      await Future.wait([writeAll(), writeAll()]);
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
      expect(index()['repositories'], contains(slug));
      expect(
        Directory(mirror)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.contains('.tmp')),
        isEmpty,
        reason: 'no orphaned temporary file',
      );
    });

    test('the index and every releases.json are UTF-8 without a BOM', () async {
      put('library/assets/$tag/ספר.bin', [1]);
      writeLibrary([asset('ספר.bin', 1)]);
      await writeAll();
      for (final path in [
        MirrorApiIndexWriter.indexFileName,
        MirrorApiIndexWriter.releasesPathOf(slug),
      ]) {
        final bytes = drive(path).readAsBytesSync();
        expect(bytes.take(3), isNot([0xEF, 0xBB, 0xBF]), reason: path);
        expect(() => utf8.decode(bytes), returnsNormally);
      }
    });

    test('a failed run removes the index it replaced', () async {
      put('library/assets/$tag/a.bin', [1]);
      writeLibrary([asset('a.bin', 1)]);
      await writeAll();
      put('library/releases.json', utf8.encode('{broken'));
      await expectLater(writeAll(), throwsA(anything));
      expect(drive(MirrorApiIndexWriter.indexFileName).existsSync(), isFalse);
    });

    test('300 and more releases are all written, newest first', () async {
      final releases = [
        for (var i = 350; i > 0; i--)
          {
            'tag': 'v$i-20260101000000',
            'isPrerelease': false,
            'isDraft': false,
            'publishedAt': '2026-01-01T00:00:00.000Z',
            'assets': <Object?>[],
          },
      ];
      put(
        'library/releases.json',
        utf8.encode(jsonEncode({'formatVersion': 1, 'releases': releases})),
      );
      await writeAll();
      final written = libraryReleases();
      expect(written, hasLength(350));
      expect(written.first['tag_name'], 'v350-20260101000000');
      expect(written.last['tag_name'], 'v1-20260101000000');
    });
  });

  test('a read-only drive is never written', () async {
    put('library/assets/$tag/a.bin', [1]);
    writeLibrary([asset('a.bin', 1)]);
    final manager = LibraryManager(dataDir: root.path, mirrorReadOnly: true);
    addTearDown(manager.dispose);
    await manager.writeMirrorApiIndex();
    expect(drive(MirrorApiIndexWriter.indexFileName).existsSync(), isFalse);
  });
}
