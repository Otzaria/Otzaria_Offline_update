import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

/// היסטוריית ה-releases של המילון והביוגרפיות בתיאור ה-API: מטא-נתונים בלבד,
/// והקובץ היחיד בכונן הוא של ה-release הנוכחי.
void main() {
  late Directory root;
  late String mirror;

  const dictionarySlug = 'Otzaria/SeforimMagicIndexer';
  const biographiesSlug = 'Otzaria/toldot-gedolei-yisrael';

  setUp(() {
    root = Directory.systemTemp.createTempSync('mirror-api-history-');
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

  String hashOf(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  CompanionReleaseRecord record(
    String tag,
    String? at,
    Map<String, String> assets, {
    bool prerelease = false,
  }) => CompanionReleaseRecord(
    tag: tag,
    prerelease: prerelease,
    publishedAt: at,
    assets: [
      for (final MapEntry(:key, :value) in assets.entries)
        CompanionReleaseAsset(
          name: key,
          size: value.length,
          sha256: hashOf(value),
        ),
    ],
  );

  CompanionMirrorEntry onDrive(
    String name,
    String content, {
    required String tag,
    String? assetName,
    String? publishedAt,
    List<CompanionReleaseRecord> history = const [],
  }) {
    final file = File(p.join(mirror, 'companions', name))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(content);
    return CompanionMirrorEntry(
      fileName: name,
      size: file.lengthSync(),
      tag: tag,
      sha256: hashOf(content),
      assetName: assetName,
      publishedAt: publishedAt,
      history: history,
    );
  }

  void writeManifest({
    CompanionMirrorEntry? dictionary,
    CompanionMirrorEntry? biographies,
  }) {
    Directory(p.join(mirror, 'companions')).createSync(recursive: true);
    File(p.join(mirror, 'companions', 'companions.json')).writeAsStringSync(
      jsonEncode(
        CompanionMirrorManifest(
          entries: {
            CompanionAsset.dictionary: ?dictionary,
            CompanionAsset.biographies: ?biographies,
          },
        ).toJson(),
      ),
    );
  }

  Future<void> writeAll() =>
      MirrorApiIndexWriter(mirrorRoot: mirror).writeAll();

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

  Map<String, dynamic> readIndex() =>
      jsonDecode(
            File(
              p.join(mirror, MirrorApiIndexWriter.indexFileName),
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  Map<String, dynamic> filesOf() =>
      readIndex()['files'] as Map<String, dynamic>;

  String url(String slug, String tag, String name) =>
      'https://github.com/$slug/releases/download/$tag/$name';

  List<Map<String, dynamic>> assetsOf(Map<String, dynamic> release) =>
      (release['assets'] as List).cast<Map<String, dynamic>>();

  List<CompanionReleaseRecord> dictionaryHistory() => [
    record('v0.4.1', '2026-12-01T08:00:00Z', {
      'lexical-v2.db': 'V2-041',
      'lexical.db': 'V1-041',
    }),
    record('v0.4.0', '2026-11-01T08:00:00Z', {
      'lexical-v2.db': 'V2-040',
      'lexical.db': 'V1-040',
    }),
    record('v0.3.0', '2026-10-01T08:00:00Z', {'lexical.db': 'V1-030'}),
  ];

  test('history is written newest first with a real published_at', () async {
    writeManifest(
      dictionary: onDrive(
        'lexical.db',
        'V2-041',
        tag: 'v0.4.1',
        assetName: 'lexical-v2.db',
        publishedAt: '2026-12-01T08:00:00Z',
        history: dictionaryHistory(),
      ),
    );
    await writeAll();

    final releases = releasesOf(dictionarySlug);
    expect(releases.map((r) => r['tag_name']), ['v0.4.1', 'v0.4.0', 'v0.3.0']);
    expect(releases.map((r) => r['published_at']), [
      '2026-12-01T08:00:00.000Z',
      '2026-11-01T08:00:00.000Z',
      '2026-10-01T08:00:00.000Z',
    ]);
    expect(releases.every((r) => r['draft'] == false), isTrue);
    expect(readIndex()['repositories'][dictionarySlug]['latest'], 'v0.4.1');
    // Otzaria's own parser reads these through the library model.
    expect(releases.map(LibraryRelease.fromJson).map((r) => r.tag), [
      'v0.4.1',
      'v0.4.0',
      'v0.3.0',
    ]);
  });

  test('a history asset with an unsafe name is left out', () async {
    writeManifest(
      dictionary: onDrive(
        'lexical.db',
        'V2-041',
        tag: 'v0.4.1',
        assetName: 'lexical-v2.db',
        publishedAt: '2026-12-01T08:00:00Z',
        history: [
          record('v0.4.0', '2026-11-01T08:00:00Z', {
            'lexical-v2.db': 'V2-040',
            r'a\b.db': 'X',
            'x.': 'Y',
            'CON.txt': 'Z',
            'Lex.DB': 'V',
            'lex.db': 'W',
          }),
        ],
      ),
    );
    await writeAll();

    final old = releasesOf(
      dictionarySlug,
    ).singleWhere((r) => r['tag_name'] == 'v0.4.0');
    expect(assetsOf(old).map((a) => a['name']), ['lexical-v2.db', 'Lex.DB']);
  });

  test('every asset of every release carries its digest', () async {
    writeManifest(
      dictionary: onDrive(
        'lexical.db',
        'V2-041',
        tag: 'v0.4.1',
        assetName: 'lexical-v2.db',
        publishedAt: '2026-12-01T08:00:00Z',
        history: dictionaryHistory(),
      ),
    );
    await writeAll();

    final releases = releasesOf(dictionarySlug);
    expect(
      {
        for (final r in releases)
          r['tag_name']: {for (final a in assetsOf(r)) a['name']: a['digest']},
      },
      {
        'v0.4.1': {
          'lexical-v2.db': 'sha256:${hashOf('V2-041')}',
          'lexical.db': 'sha256:${hashOf('V1-041')}',
        },
        'v0.4.0': {
          'lexical-v2.db': 'sha256:${hashOf('V2-040')}',
          'lexical.db': 'sha256:${hashOf('V1-040')}',
        },
        'v0.3.0': {'lexical.db': 'sha256:${hashOf('V1-030')}'},
      },
    );
    expect(assetsOf(releases[1]).first['size'], 6);
  });

  test('only the current release has files on the drive', () async {
    writeManifest(
      dictionary: onDrive(
        'lexical.db',
        'V2-041',
        tag: 'v0.4.1',
        assetName: 'lexical-v2.db',
        publishedAt: '2026-12-01T08:00:00Z',
        history: dictionaryHistory(),
      ),
    );
    await writeAll();

    final dictionaryFiles = filesOf().keys.where(
      (k) => k.contains('SeforimMagicIndexer'),
    );
    expect(dictionaryFiles, [url(dictionarySlug, 'v0.4.1', 'lexical-v2.db')]);
    expect(
      filesOf()[dictionaryFiles.single],
      containsPair('path', 'companions/lexical.db'),
    );
    // The historical assets keep Otzaria's URL shape, but nothing answers them.
    final old = assetsOf(releasesOf(dictionarySlug)[1]).first;
    expect(
      old['browser_download_url'],
      url(dictionarySlug, 'v0.4.0', 'lexical-v2.db'),
    );
    expect(filesOf().containsKey(old['browser_download_url']), isFalse);
    // The other asset of the current release is described, not served.
    expect(
      filesOf().containsKey(url(dictionarySlug, 'v0.4.1', 'lexical.db')),
      isFalse,
    );
  });

  test('a current release missing from the list is still first', () async {
    writeManifest(
      biographies: onDrive(
        'biographies-app.json.gz',
        'B-04',
        tag: 'v0.4.0',
        publishedAt: '2026-12-01T08:00:00Z',
        history: [
          record('v0.3.0', '2026-11-01T08:00:00Z', {
            'biographies-app.json.gz': 'B-03',
          }),
        ],
      ),
    );
    await writeAll();

    final releases = releasesOf(biographiesSlug);
    expect(releases.map((r) => r['tag_name']), ['v0.4.0', 'v0.3.0']);
    expect(readIndex()['repositories'][biographiesSlug]['latest'], 'v0.4.0');
    expect(filesOf().keys.where((k) => k.contains('toldot')), [
      url(biographiesSlug, 'v0.4.0', 'biographies-app.json.gz'),
    ]);
  });

  test('a prerelease keeps its flag and the list is sorted by date', () async {
    writeManifest(
      biographies: onDrive(
        'biographies-app.json.gz',
        'B-04',
        tag: 'v0.4.0',
        publishedAt: '2026-12-01T08:00:00Z',
        history: [
          record('v0.3.0', '2026-11-01T08:00:00Z', {
            'biographies-app.json.gz': 'B-03',
          }),
          record('v0.4.0', '2026-12-01T08:00:00Z', {
            'biographies-app.json.gz': 'B-04',
          }),
          record('v0.3.1-rc', '2026-11-20T08:00:00Z', {
            'biographies-app.json.gz': 'B-031',
          }, prerelease: true),
        ],
      ),
    );
    await writeAll();

    final releases = releasesOf(biographiesSlug);
    expect(releases.map((r) => r['tag_name']), [
      'v0.4.0',
      'v0.3.1-rc',
      'v0.3.0',
    ]);
    expect(releases.map((r) => r['prerelease']), [false, true, false]);
  });

  test('without history the output is the single release of before', () async {
    writeManifest(
      dictionary: onDrive(
        'lexical.db',
        'V2-041',
        tag: 'v0.4.1',
        assetName: 'lexical-v2.db',
        publishedAt: '2026-12-01T08:00:00Z',
      ),
    );
    await writeAll();

    final releases = releasesOf(dictionarySlug);
    expect(releases, hasLength(1));
    expect(assetsOf(releases.single).map((a) => a['name']), ['lexical-v2.db']);
  });

  test('history alone does not create a repository without the file', () async {
    writeManifest(
      dictionary: CompanionMirrorEntry(
        fileName: 'lexical.db',
        size: 6,
        tag: 'v0.4.1',
        history: dictionaryHistory(),
      ),
    );
    await writeAll();

    expect(readIndex()['repositories'].containsKey(dictionarySlug), isFalse);
    expect(
      File(
        p.joinAll([
          mirror,
          'api',
          'Otzaria',
          'SeforimMagicIndexer',
          'releases.json',
        ]),
      ).existsSync(),
      isFalse,
    );
  });

  test('companions.json round trips history and ignores damaged records', () {
    final entry = CompanionMirrorEntry.fromJson({
      'fileName': 'lexical.db',
      'size': 4,
      'tag': 'v1',
      'history': [
        {
          'tag': 'v1',
          'publishedAt': '2026-12-01T08:00:00Z',
          'assets': [
            {'name': 'lexical.db', 'size': 4, 'sha256': 'ab'},
            {'size': 3},
          ],
        },
        {'tag': ''},
        'nonsense',
        {'tag': 'v0', 'publishedAt': 'not a date'},
      ],
    });
    expect(entry.history.map((r) => r.tag), ['v1', 'v0']);
    expect(entry.history[0].assets.map((a) => a.name), ['lexical.db']);
    expect(entry.history[1].publishedAt, isNull);
    expect(CompanionMirrorEntry.fromJson(entry.toJson()).history, hasLength(2));
    expect(
      CompanionMirrorEntry.fromJson({'fileName': 'x', 'size': 1}).history,
      isEmpty,
    );
  });
}
