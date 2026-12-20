import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;

/// The dictionary asset name and the `published_at` of the companion releases.
void main() {
  const tag = 'v40-20261201064231';

  late Directory root;
  late String mirror;

  String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

  File drive(String relative) =>
      File(p.joinAll([mirror, ...relative.split('/')]));

  List<int> put(String relative, List<int> bytes) {
    drive(relative)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return bytes;
  }

  void writeLibrary() {
    put('library/assets/$tag/seforim.db.zst', [1, 2]);
    put(
      'library/releases.json',
      utf8.encode(
        jsonEncode({
          'formatVersion': 1,
          'releases': [
            {
              'tag': tag,
              'isPrerelease': false,
              'isDraft': false,
              'publishedAt': '2026-12-01T06:42:31.000Z',
              'assets': [
                {
                  'name': 'seforim.db.zst',
                  'downloadUrl': 'assets/$tag/seforim.db.zst',
                  'size': 2,
                },
              ],
            },
          ],
        }),
      ),
    );
  }

  void writeCompanions({String? assetName, String? publishedAt}) {
    final dict = put('companions/lexical.db', utf8.encode('DICT'));
    final bio = put('companions/biographies-app.json.gz', utf8.encode('BIO'));
    put(
      'companions/companions.json',
      utf8.encode(
        jsonEncode(
          CompanionMirrorManifest(
            entries: {
              CompanionAsset.dictionary: CompanionMirrorEntry(
                fileName: 'lexical.db',
                size: dict.length,
                tag: 'dict-v7',
                sha256: hashOf(dict),
                assetName: assetName,
                publishedAt: publishedAt,
              ),
              CompanionAsset.biographies: CompanionMirrorEntry(
                fileName: 'biographies-app.json.gz',
                size: bio.length,
                tag: 'v0.3.0',
                sha256: hashOf(bio),
                publishedAt: publishedAt,
              ),
            },
          ).toJson(),
        ),
      ),
    );
  }

  Future<void> writeAll() =>
      MirrorApiIndexWriter(mirrorRoot: mirror).writeAll();

  Map<String, dynamic> filesOf() =>
      (jsonDecode(drive(MirrorApiIndexWriter.indexFileName).readAsStringSync())
              as Map<String, dynamic>)['files']
          as Map<String, dynamic>;

  Map<String, dynamic> releaseIn(String slug) =>
      (jsonDecode(
                drive(
                  MirrorApiIndexWriter.releasesPathOf(slug),
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>()
          .single;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mirror-api-published-');
    mirror = p.join(root.path, 'mirror');
    Directory(mirror).createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  for (final (recorded, served) in [
    ('lexical-v2.db', 'lexical-v2.db'),
    ('lexical.db', 'lexical.db'),
    (null, 'lexical.db'),
    ('other.db', 'lexical.db'),
  ]) {
    test('dictionary recorded as $recorded is served as $served', () async {
      writeLibrary();
      writeCompanions(assetName: recorded, publishedAt: '2026-11-20T08:00:00Z');
      await writeAll();

      final dictionary = releaseIn(
        MirrorApiIndexWriter.dictionaryRepositorySlug,
      );
      final asset = (dictionary['assets'] as List).single as Map;
      expect(asset['name'], served);
      expect(asset['digest'], 'sha256:${hashOf(utf8.encode('DICT'))}');
      expect(dictionary['published_at'], '2026-11-20T08:00:00.000Z');
      expect(filesOf()[asset['browser_download_url']], {
        'path': 'companions/lexical.db',
        'size': 4,
        'sha256': hashOf(utf8.encode('DICT')),
      });
    });
  }

  test('biographies: digest and published_at; none without a date', () async {
    writeLibrary();
    writeCompanions(publishedAt: '2026-11-21T09:30:00+02:00');
    await writeAll();
    final bio = releaseIn(MirrorApiIndexWriter.biographiesRepositorySlug);
    expect(bio['published_at'], '2026-11-21T07:30:00.000Z');
    expect(bio['created_at'], bio['published_at']);
    expect(
      ((bio['assets'] as List).single as Map)['digest'],
      'sha256:${hashOf(utf8.encode('BIO'))}',
    );

    writeCompanions();
    await writeAll();
    expect(
      releaseIn(MirrorApiIndexWriter.biographiesRepositorySlug),
      isNot(contains('published_at')),
    );
  });

  test('the new companions.json fields survive a round trip', () {
    const entry = CompanionMirrorEntry(
      fileName: 'lexical.db',
      size: 1,
      assetName: 'lexical-v2.db',
      publishedAt: '2026-11-20T08:00:00Z',
    );
    final back = CompanionMirrorEntry.fromJson(entry.toJson());
    expect(back.assetName, 'lexical-v2.db');
    expect(back.publishedAt, '2026-11-20T08:00:00Z');
    expect(
      const CompanionMirrorEntry(fileName: 'a', size: 1).toJson(),
      isNot(anyOf(contains('assetName'), contains('publishedAt'))),
    );
  });
}
