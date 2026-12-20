import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;

import 'support/biographies_fixture.dart';

/// משיכת היסטוריית ה-releases של המילון והביוגרפיות בהכנת המראה.
void main() {
  late Directory tempDir;
  late String destDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('companions-history-');
    destDir = p.join(tempDir.path, 'companions');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Uint8List bodyOf(String name, String tag) => name == 'biographies-app.json.gz'
      ? biographyBundle(tag)
      : Uint8List.fromList(utf8.encode('payload:$name:$tag'));

  Map<String, dynamic> asset(String name, String tag) => {
    'name': name,
    'browser_download_url': 'https://github.com/x/releases/download/$tag/$name',
    'size': bodyOf(name, tag).length,
    'id': tag.hashCode.abs() + name.hashCode.abs(),
    'updated_at': '2026-08-01T00:00:00Z',
    'digest': 'sha256:${sha256.convert(bodyOf(name, tag))}',
  };

  Map<String, dynamic> release(
    String tag,
    String at,
    List<String> names, {
    bool draft = false,
    bool prerelease = false,
  }) => {
    'tag_name': tag,
    'draft': draft,
    'prerelease': prerelease,
    'published_at': at,
    'assets': [for (final n in names) asset(n, tag)],
  };

  ({CompanionAssetsMirror mirror, List<String> urls}) build({
    bool listsDown = false,
    bool oneRelease = false,
    String dictionaryTag = 'v0.4.1',
  }) {
    final urls = <String>[];
    final client = MockClient.streaming((request, _) async {
      final url = request.url.toString();
      urls.add(url);
      Object? json;
      var status = 200;
      final map = const BiographyMapFixture().response(request.url);
      if (map != null) {
        return http.StreamedResponse(
          Stream.value(map),
          200,
          contentLength: map.length,
        );
      }
      if (url.contains('/releases?per_page=')) {
        if (listsDown) {
          status = 403;
        } else if (oneRelease) {
          json = [
            release(
              url.contains('SeforimMagicIndexer') ? dictionaryTag : 'v0.3.0',
              '2026-12-01T08:00:00Z',
              [
                url.contains('SeforimMagicIndexer')
                    ? 'lexical.db'
                    : 'biographies-app.json.gz',
              ],
            ),
          ];
        } else if (url.contains('SeforimMagicIndexer')) {
          json = [
            release('v0.5.0-draft', '2026-12-20T08:00:00Z', [
              'lexical.db',
            ], draft: true),
            release(dictionaryTag, '2026-12-01T08:00:00Z', [
              'lexical-v2.db',
              'lexical.db',
            ]),
            release('v0.4.0', '2026-11-01T08:00:00Z', [
              'lexical-v2.db',
              'lexical.db',
            ]),
            release('v0.3.0', '2026-10-01T08:00:00Z', ['lexical.db']),
          ];
        } else if (url.contains('toldot-gedolei-yisrael')) {
          json = [
            release('v0.3.0', '2026-11-21T07:30:00Z', [
              'biographies-app.json.gz',
            ]),
            release('v0.2.0', '2026-10-21T07:30:00Z', [
              'biographies-app.json.gz',
            ], prerelease: true),
          ];
        } else {
          status = 404;
        }
      } else if (url.contains('SeforimMagicIndexer/releases/latest')) {
        json = release(dictionaryTag, '2026-12-01T08:00:00Z', [
          'lexical-v2.db',
          'lexical.db',
        ]);
      } else if (url.contains('toldot-gedolei-yisrael/releases/latest')) {
        json = release('v0.3.0', '2026-11-21T07:30:00Z', [
          'biographies-app.json.gz',
        ]);
      } else if (url.contains('otzaria-library/releases/latest')) {
        json = release('lib-v9', '2026-11-01T00:00:00Z', [
          'talmud_bavli_latest.tar.zst',
        ]);
      } else if (url.contains('otzar-HB_catalog/releases/latest')) {
        json = release('cat-v3', '2026-11-01T00:00:00Z', [
          'otzar-HB_catalog.db.zst',
          'version.txt',
        ]);
      } else {
        final parts = url.split('/');
        final body = parts.last == 'version.txt'
            ? Uint8List.fromList(utf8.encode('55'))
            : bodyOf(parts.last, parts[parts.length - 2]);
        return http.StreamedResponse(
          Stream.value(body),
          200,
          contentLength: body.length,
        );
      }
      final body = Uint8List.fromList(utf8.encode(jsonEncode(json ?? {})));
      return http.StreamedResponse(
        Stream.value(body),
        status,
        contentLength: body.length,
      );
    });
    return (mirror: CompanionAssetsMirror(httpClient: client), urls: urls);
  }

  Future<CompanionMirrorManifest> sync(CompanionAssetsMirror mirror) =>
      mirror.sync(destDir: destDir);

  String digestOf(String name, String tag) =>
      sha256.convert(bodyOf(name, tag)).toString();

  test('dictionary and biographies carry the recent releases', () async {
    final run = build();
    final manifest = await sync(run.mirror);

    final dictionary = manifest.entries[CompanionAsset.dictionary]!;
    expect(dictionary.history.map((r) => r.tag), [
      'v0.4.1',
      'v0.4.0',
      'v0.3.0',
    ]);
    expect(dictionary.history.map((r) => r.publishedAt), [
      '2026-12-01T08:00:00Z',
      '2026-11-01T08:00:00Z',
      '2026-10-01T08:00:00Z',
    ]);
    // Both dictionary asset names of every old release are known.
    expect(
      {for (final a in dictionary.history[1].assets) a.name: a.sha256},
      {
        'lexical-v2.db': digestOf('lexical-v2.db', 'v0.4.0'),
        'lexical.db': digestOf('lexical.db', 'v0.4.0'),
      },
    );
    final biographies = manifest.entries[CompanionAsset.biographies]!;
    expect(biographies.history.map((r) => r.tag), ['v0.3.0', 'v0.2.0']);
    expect(biographies.history[1].prerelease, isTrue);
    expect(manifest.entries[CompanionAsset.talmud]!.history, isEmpty);
    expect(manifest.entries[CompanionAsset.catalog]!.history, isEmpty);
    expect(manifest.entries[CompanionAsset.biographyLinks]!.history, isEmpty);

    final saved = await CompanionMirrorManifest.load(destDir);
    expect(
      saved!.entries[CompanionAsset.dictionary]!.history.map((r) => r.tag),
      ['v0.4.1', 'v0.4.0', 'v0.3.0'],
    );
  });

  test('a draft is never written down', () async {
    final manifest = await sync(build().mirror);
    expect(
      manifest.entries[CompanionAsset.dictionary]!.history.map((r) => r.tag),
      isNot(contains('v0.5.0-draft')),
    );
  });

  test('one list request per repository, no more', () async {
    final run = build();
    await sync(run.mirror);
    expect(
      run.urls.where((u) => u.contains('/releases?per_page=100')),
      hasLength(2),
    );
  });

  test('an unchanged tag keeps its history without asking again', () async {
    final first = build();
    await sync(first.mirror);
    final second = build(listsDown: true);
    final manifest = await sync(second.mirror);

    expect(
      second.urls.where((u) => u.contains('/releases?per_page=')),
      isEmpty,
    );
    expect(
      manifest.entries[CompanionAsset.dictionary]!.history.map((r) => r.tag),
      ['v0.4.1', 'v0.4.0', 'v0.3.0'],
    );
  });

  test('a sparse history left by a failed list is asked for again', () async {
    await sync(build(listsDown: true).mirror);
    final retry = build();
    final manifest = await sync(retry.mirror);

    expect(
      retry.urls.where((u) => u.contains('/releases?per_page=')),
      hasLength(2),
    );
    expect(
      manifest.entries[CompanionAsset.dictionary]!.history.map((r) => r.tag),
      ['v0.4.1', 'v0.4.0', 'v0.3.0'],
    );
  });

  test('a repository with one release is not asked again', () async {
    await sync(build(oneRelease: true).mirror);
    final second = build(oneRelease: true);
    await sync(second.mirror);
    expect(
      second.urls.where((u) => u.contains('/releases?per_page=')),
      isEmpty,
    );
  });

  test('a failed list leaves the sync intact, with no history yet', () async {
    final manifest = await sync(build(listsDown: true).mirror);

    final dictionary = manifest.entries[CompanionAsset.dictionary]!;
    expect(dictionary.tag, 'v0.4.1');
    expect(dictionary.history.map((r) => r.tag), ['v0.4.1']);
    expect(
      File(p.join(destDir, 'lexical.db')).existsSync(),
      isTrue,
      reason: 'the file is on the drive',
    );
    expect(
      manifest.entries[CompanionAsset.biographies]!.history.map((r) => r.tag),
      ['v0.3.0'],
    );
  });

  test(
    'a failed list keeps what the drive knew and adds the new release',
    () async {
      await sync(build(dictionaryTag: 'v0.4.0').mirror);
      final next = await sync(build(listsDown: true).mirror);

      expect(
        next.entries[CompanionAsset.dictionary]!.history.map((r) => r.tag),
        ['v0.4.1', 'v0.4.0', 'v0.3.0'],
      );
      expect(
        next.entries[CompanionAsset.dictionary]!.history[1].assets.map(
          (a) => a.sha256,
        ),
        contains(digestOf('lexical-v2.db', 'v0.4.0')),
      );
    },
  );
}
