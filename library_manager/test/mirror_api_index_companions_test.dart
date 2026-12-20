import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

/// התיאור הסטטי של הנלווים: מה אוצריא מבקשת מ-GitHub, ואיזה קובץ בכונן עונה.
const _blob = '0123456789abcdef0123456789abcdef01234567';

void main() {
  late Directory root;
  late String mirror;
  final logs = <String>[];

  setUp(() {
    logs.clear();
    root = Directory.systemTemp.createTempSync('mirror-api-companions-');
    mirror = p.join(root.path, 'mirror');
    Directory(
      p.join(mirror, 'library', 'assets', 'v2'),
    ).createSync(recursive: true);
    File(
      p.join(mirror, 'library', 'assets', 'v2', 'a.bin'),
    ).writeAsBytesSync([1]);
    File(p.join(mirror, 'library', 'releases.json')).writeAsStringSync(
      jsonEncode({
        'formatVersion': 1,
        'releases': [
          {
            'tag': 'v2',
            'isPrerelease': false,
            'isDraft': false,
            'publishedAt': '2026-11-01T10:00:00.000Z',
            'assets': [
              {'name': 'a.bin', 'downloadUrl': 'assets/v2/a.bin', 'size': 1},
            ],
          },
        ],
      }),
    );
  });
  tearDown(() => root.deleteSync(recursive: true));

  String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

  List<int> put(String name, String content) {
    final bytes = utf8.encode(content);
    final file = File(p.join(mirror, 'companions', name));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
    return bytes;
  }

  CompanionMirrorEntry entryFor(
    String name,
    String content, {
    String? tag,
    int? version,
    bool compressed = false,
    bool withSha = true,
  }) {
    final bytes = put(name, content);
    return CompanionMirrorEntry(
      fileName: name,
      size: bytes.length,
      tag: tag,
      sha256: withSha ? hashOf(bytes) : null,
      version: version,
      compressed: compressed,
    );
  }

  void writeManifest({
    CompanionMirrorEntry? talmud,
    CompanionMirrorEntry? catalog,
    CompanionMirrorEntry? dictionary,
    CompanionMirrorEntry? biographies,
    CompanionMirrorEntry? authorLinks,
  }) {
    File(p.join(mirror, 'companions', 'companions.json')).writeAsStringSync(
      jsonEncode(
        CompanionMirrorManifest(
          entries: {
            CompanionAsset.talmud: ?talmud,
            CompanionAsset.catalog: ?catalog,
            CompanionAsset.dictionary: ?dictionary,
            CompanionAsset.biographies: ?biographies,
            CompanionAsset.biographyLinks: ?authorLinks,
          },
        ).toJson(),
      ),
    );
  }

  void fullDrive() => writeManifest(
    talmud: entryFor('talmud_bavli_latest.tar.zst', 'T', tag: 'lib-v9'),
    catalog: entryFor(
      'otzar-HB_catalog.db.zst',
      'CAT',
      version: 55,
      compressed: true,
    ),
    dictionary: entryFor('lexical.db', 'DICT', tag: 'dict-v7'),
    biographies: entryFor('biographies-app.json.gz', 'BIO', tag: 'v0.3.0'),
    authorLinks: entryFor(
      'author-biographies-$_blob.json',
      '{"version":1,"authors":{"a":"b"}}',
    ),
  );

  Future<void> writeAll() =>
      MirrorApiIndexWriter(mirrorRoot: mirror, onLog: logs.add).writeAll();

  Map<String, dynamic> readIndex() =>
      jsonDecode(
            File(
              p.join(mirror, MirrorApiIndexWriter.indexFileName),
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  List<Map<String, dynamic>> releasesOf(String slug) =>
      (jsonDecode(
                File(
                  p.joinAll([
                    mirror,
                    'api',
                    ...slug.split('/'),
                    'releases.json',
                  ]),
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();

  Map<String, dynamic> filesOf() =>
      readIndex()['files'] as Map<String, dynamic>;

  Map<String, dynamic> repositoriesOf() =>
      readIndex()['repositories'] as Map<String, dynamic>;

  const talmudSlug = 'Otzaria/otzaria-library';
  const catalogSlug = 'Otzaria/otzar-HB_catalog';
  const dictionarySlug = 'Otzaria/SeforimMagicIndexer';
  const biographiesSlug = 'Otzaria/toldot-gedolei-yisrael';
  const authorLinksUrl =
      'https://raw.githubusercontent.com/Otzaria/otzaria-library/main/'
      'author_biographies.json';

  String url(String slug, String tag, String name) =>
      'https://github.com/$slug/releases/download/$tag/$name';

  Map<String, dynamic> assetNamed(Map<String, dynamic> release, String name) =>
      (release['assets'] as List).cast<Map<String, dynamic>>().singleWhere(
        (a) => a['name'] == name,
      );

  test(
    'talmud: one release, digest of the archive, file on the drive',
    () async {
      fullDrive();
      await writeAll();

      expect(repositoriesOf()[talmudSlug], {
        'releases': 'api/Otzaria/otzaria-library/releases.json',
        'latest': 'lib-v9',
      });
      final parsed = releasesOf(talmudSlug).map(LibraryRelease.fromJson).single;
      expect(parsed.tag, 'lib-v9');
      expect(parsed.isDraft, isFalse);
      expect(parsed.isPrerelease, isFalse);
      final asset = assetNamed(
        releasesOf(talmudSlug).single,
        'talmud_bavli_latest.tar.zst',
      );
      expect(asset['digest'], 'sha256:${hashOf(utf8.encode('T'))}');
      expect(asset['size'], 1);
      expect(asset['state'], 'uploaded');
      final key = url(talmudSlug, 'lib-v9', 'talmud_bavli_latest.tar.zst');
      expect(asset['browser_download_url'], key);
      expect(filesOf()[key], {
        'path': 'companions/talmud_bavli_latest.tar.zst',
        'size': 1,
        'sha256': hashOf(utf8.encode('T')),
      });
    },
  );

  test('catalog: archive plus a derived version.txt', () async {
    fullDrive();
    await writeAll();

    final release = releasesOf(catalogSlug).single;
    expect(release['tag_name'], 'v55');
    expect(repositoriesOf()[catalogSlug]['latest'], 'v55');
    final names = (release['assets'] as List).map((a) => (a as Map)['name']);
    expect(names, ['otzar-HB_catalog.db.zst', 'version.txt']);
    final versionKey = url(catalogSlug, 'v55', 'version.txt');
    final versionEntry = filesOf()[versionKey] as Map<String, dynamic>;
    expect(versionEntry['path'], 'api/Otzaria/otzar-HB_catalog/version.txt');
    expect(
      File(
        p.join(mirror, versionEntry['path'] as String),
      ).readAsStringSync().trim(),
      '55',
    );
    expect(
      filesOf()[url(catalogSlug, 'v55', 'otzar-HB_catalog.db.zst')],
      containsPair('path', 'companions/otzar-HB_catalog.db.zst'),
    );
  });

  test('catalog without a recorded version is left out', () async {
    fullDrive();
    final manifest =
        jsonDecode(
              File(
                p.join(mirror, 'companions', 'companions.json'),
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    (manifest['catalog'] as Map).remove('version');
    File(
      p.join(mirror, 'companions', 'companions.json'),
    ).writeAsStringSync(jsonEncode(manifest));

    await writeAll();

    expect(repositoriesOf().containsKey(catalogSlug), isFalse);
  });

  test('dictionary and biographies keep Otzaria asset names', () async {
    fullDrive();
    await writeAll();

    final dictionary = releasesOf(dictionarySlug).single;
    expect(dictionary['tag_name'], 'dict-v7');
    expect(
      assetNamed(dictionary, 'lexical.db')['browser_download_url'] as String,
      endsWith('/lexical.db'),
    );
    final biographies = releasesOf(biographiesSlug).single;
    expect(biographies['tag_name'], 'v0.3.0');
    expect(
      assetNamed(
        biographies,
        'biographies-app.json.gz',
      )['browser_download_url'],
      endsWith('/biographies-app.json.gz'),
    );
    expect(
      filesOf()[url(biographiesSlug, 'v0.3.0', 'biographies-app.json.gz')],
      containsPair('path', 'companions/biographies-app.json.gz'),
    );
  });

  test('the raw author links file is a URL key, with its hash', () async {
    fullDrive();
    await writeAll();

    final bytes = utf8.encode('{"version":1,"authors":{"a":"b"}}');
    expect(filesOf()[authorLinksUrl], {
      'path': 'companions/author-biographies-$_blob.json',
      'size': bytes.length,
      'sha256': hashOf(bytes),
    });
  });

  test(
    'every URL is a key, every path is safe, relative and complete',
    () async {
      fullDrive();
      File(p.join(mirror, 'library', 'changes', 'v2-20261101000000.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('notes');
      await writeAll();

      for (final slug in [
        talmudSlug,
        catalogSlug,
        dictionarySlug,
        biographiesSlug,
      ]) {
        for (final asset in releasesOf(slug).single['assets'] as List) {
          final key = (asset as Map)['browser_download_url'] as String;
          expect(filesOf(), contains(key), reason: key);
        }
      }
      for (final MapEntry(:key, :value) in filesOf().entries) {
        final entry = value as Map<String, dynamic>;
        final path = entry['path'] as String;
        expect(Uri.parse(key).hasScheme, isTrue);
        expect(path, isNot(startsWith('/')));
        expect(path, isNot(contains(r'\')));
        expect(path, isNot(contains(':')));
        expect(path.split('/'), isNot(contains('..')));
        final file = File(p.joinAll([mirror, ...path.split('/')]));
        expect(file.lengthSync(), entry['size'], reason: key);
        if (entry['sha256'] != null) {
          expect(hashOf(file.readAsBytesSync()), entry['sha256'], reason: key);
        }
      }
    },
  );

  test('a missing or truncated file is not listed', () async {
    fullDrive();
    File(p.join(mirror, 'companions', 'lexical.db')).deleteSync();
    File(
      p.join(mirror, 'companions', 'biographies-app.json.gz'),
    ).writeAsBytesSync([1]);
    File(
      p.join(mirror, 'companions', 'author-biographies-$_blob.json'),
    ).deleteSync();
    await writeAll();

    expect(repositoriesOf().keys, [
      'Otzaria/SeforimLibrary',
      talmudSlug,
      catalogSlug,
    ]);
    expect(
      File(
        p.join(
          mirror,
          'api',
          'Otzaria',
          'SeforimMagicIndexer',
          'releases.json',
        ),
      ).existsSync(),
      isFalse,
    );
    expect(filesOf(), isNot(contains(authorLinksUrl)));
    expect(
      logs,
      containsAll([
        contains('lexical.db left out: not on the drive'),
        contains('biographies-app.json.gz left out: 1 bytes'),
      ]),
    );
  });

  test('a repository that disappears loses its releases file', () async {
    fullDrive();
    await writeAll();
    final releasesFile = File(
      p.join(mirror, 'api', 'Otzaria', 'otzar-HB_catalog', 'releases.json'),
    );
    final versionFile = File(
      p.join(mirror, 'api', 'Otzaria', 'otzar-HB_catalog', 'version.txt'),
    );
    expect(releasesFile.existsSync() && versionFile.existsSync(), isTrue);

    File(p.join(mirror, 'companions', 'otzar-HB_catalog.db.zst')).deleteSync();
    await writeAll();

    expect(releasesFile.existsSync(), isFalse);
    expect(versionFile.existsSync(), isFalse);
  });

  test('an unsafe recorded file name is left out', () async {
    fullDrive();
    final manifest =
        jsonDecode(
              File(
                p.join(mirror, 'companions', 'companions.json'),
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    (manifest['dictionary'] as Map)['fileName'] = '../library/releases.json';
    File(
      p.join(mirror, 'companions', 'companions.json'),
    ).writeAsStringSync(jsonEncode(manifest));

    await writeAll();

    expect(repositoriesOf().containsKey(dictionarySlug), isFalse);
    expect(logs, contains(contains('unsafe file name')));
  });

  test('notes are URL keys of the release download form, not assets', () async {
    File(p.join(mirror, 'library', 'changes', 'v2-20261101000000.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('hello');
    File(
      p.join(mirror, 'library', 'changes', 'bad tag.md'),
    ).writeAsStringSync('x');
    File(
      p.join(mirror, 'library', 'changes', 'readme.txt'),
    ).writeAsStringSync('x');

    await writeAll();

    final key = url(
      'Otzaria/SeforimLibrary',
      'v2-20261101000000',
      'library-changes.md',
    );
    expect(filesOf()[key], {
      'path': 'library/changes/v2-20261101000000.md',
      'size': 5,
    });
    expect(filesOf().keys.where((k) => k.endsWith('library-changes.md')), [
      key,
    ]);
    final assets =
        (releasesOf('Otzaria/SeforimLibrary').single['assets'] as List).map(
          (a) => (a as Map)['name'],
        );
    expect(assets, ['a.bin']);
  });

  test('a corrupt companions.json costs only the companions', () async {
    fullDrive();
    File(
      p.join(mirror, 'companions', 'companions.json'),
    ).writeAsStringSync('{"talmud": 5');

    await writeAll();

    expect(repositoriesOf().keys, ['Otzaria/SeforimLibrary']);
    expect(logs, contains(contains('companions.json left out')));
    // Left out by both the writer and isCurrent: a source that cannot be used
    // must not block a hand-off for ever.
    expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);

    fullDrive();
    expect(
      await MirrorApiIndexWriter.isCurrent(mirror),
      isFalse,
      reason: 'a repaired file makes the index stale',
    );
  });

  test('without a library the companions are still described', () async {
    fullDrive();
    File(p.join(mirror, 'library', 'releases.json')).deleteSync();

    await writeAll();

    expect(
      File(p.join(mirror, MirrorApiIndexWriter.indexFileName)).existsSync(),
      isTrue,
    );
    expect(repositoriesOf().keys, [
      talmudSlug,
      catalogSlug,
      dictionarySlug,
      biographiesSlug,
    ]);
  });

  group('isCurrent', () {
    test('records and follows companions.json and the notes', () async {
      fullDrive();
      await writeAll();
      expect(
        readIndex()['source'],
        containsPair('companionsManifest', isA<Map>()),
      );
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);

      writeManifest(
        talmud: entryFor('talmud_bavli_latest.tar.zst', 'T', tag: 'lib-v10'),
      );
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);

      File(p.join(mirror, 'library', 'changes', 'v3.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('n');
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      await writeAll();
      expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
    });

    test(
      'an index from before companions existed is stale once they do',
      () async {
        await writeAll();
        expect(await MirrorApiIndexWriter.isCurrent(mirror), isTrue);
        fullDrive();
        expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
      },
    );
  });

  /// אוצריא מפרשת את התשובה לפי חוקים משלה; כאן בלבד חוזה הצורה, בלי לייבא
  /// אותה: איתור הנכס לפי שם/סיומת, ופתרון הכתובת בעזרת `files`.
  group('Otzaria-side lookups', () {
    Uri normalized(String raw) {
      final u = Uri.parse(raw);
      return Uri(
        scheme: u.scheme.toLowerCase(),
        host: u.host.toLowerCase(),
        pathSegments: u.pathSegments,
      );
    }

    Future<Map<String, dynamic>> latestOf(String slug) async {
      final repo = repositoriesOf()[slug] as Map<String, dynamic>;
      final releases =
          (jsonDecode(
                    File(
                      p.join(mirror, repo['releases'] as String),
                    ).readAsStringSync(),
                  )
                  as List)
              .cast<Map<String, dynamic>>();
      return releases.singleWhere((r) => r['tag_name'] == repo['latest']);
    }

    String? resolve(String assetUrl) {
      final index = {
        for (final MapEntry(:key, :value) in filesOf().entries)
          normalized(key).toString(): value as Map<String, dynamic>,
      };
      return index[normalized(assetUrl).toString()]?['path'] as String?;
    }

    test('every asset Otzaria picks resolves to a file', () async {
      fullDrive();
      await writeAll();

      Iterable<Map<String, dynamic>> assetsOf(Map<String, dynamic> r) =>
          (r['assets'] as List).cast<Map<String, dynamic>>();

      final talmud = assetsOf(
        await latestOf(talmudSlug),
      ).singleWhere((a) => a['name'] == 'talmud_bavli_latest.tar.zst');
      final catalog = assetsOf(await latestOf(catalogSlug));
      final db = catalog.singleWhere(
        (a) => a['name'] == 'otzar-HB_catalog.db.zst',
      );
      final version = catalog.singleWhere((a) => a['name'] == 'version.txt');
      final dictionary = assetsOf(await latestOf(dictionarySlug)).singleWhere(
        (a) => (a['browser_download_url'] as String).endsWith('/lexical.db'),
      );
      final bio = assetsOf(await latestOf(biographiesSlug)).singleWhere(
        (a) => (a['browser_download_url'] as String).endsWith(
          '/biographies-app.json.gz',
        ),
      );

      for (final asset in [talmud, db, version, dictionary, bio]) {
        expect(resolve(asset['browser_download_url'] as String), isNotNull);
      }
      expect(
        resolve(authorLinksUrl),
        'companions/author-biographies-$_blob.json',
      );
      expect(
        resolve(url('Otzaria/SeforimLibrary', 'v9', 'library-changes.md')),
        isNull,
      );
    });
  });
}
