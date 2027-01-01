import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/src/services/personal_releases_client.dart';
import 'package:library_manager/src/services/readable_releases_client.dart';
import 'package:library_manager/src/services/recent_library_releases_client.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

const _html = '<html><body>blocked</body></html>';
const _manifestUrl = 'https://github.com/m.json';

void main() {
  late int requests;
  late Object body;
  late RecentLibraryReleasesClient client;

  setUp(() {
    requests = 0;
    body = _html;
    final httpClient = MockClient((_) async {
      requests++;
      final bytes = body is String ? utf8.encode(body as String) : body;
      return http.Response.bytes(bytes as List<int>, 200);
    });
    addTearDown(httpClient.close);
    client = RecentLibraryReleasesClient(httpClient: httpClient);
  });

  Matcher blocked(String host) => throwsA(
    isA<LibraryHttpException>()
        .having((e) => e.isBlockedByFilter, 'isBlockedByFilter', isTrue)
        .having((e) => e.uri.host, 'host', host)
        .having((e) => e.responseSnippet, 'snippet', contains('blocked'))
        .having(
          (e) => '$e',
          'message',
          AppL10n.strings.appDomain.networkBlockedByFilter(200, host),
        ),
  );

  test('an HTML page instead of the releases list is a filter block', () async {
    await expectLater(client.fetchFreshReleases(), blocked('api.github.com'));
    expect(client.lastFetchedReleases, isNull);

    body = '\uFEFF\r\n $_html';
    await expectLater(client.fetchReleases(), blocked('api.github.com'));

    body = '[]';
    expect(await client.fetchReleases(), isEmpty);
  });

  test('filter diagnostics retain the response headers and page URL', () async {
    final transport = MockClient((request) async {
      if (request.url.queryParameters['page'] == '1') {
        return http.Response(jsonEncode(List.filled(100, {})), 200);
      }
      return http.Response(_html, 200, headers: {'via': 'test-filter'});
    });
    addTearDown(transport.close);
    final releases = RecentLibraryReleasesClient(httpClient: transport);
    await expectLater(
      releases.fetchFreshReleases(),
      throwsA(
        isA<LibraryHttpException>()
            .having((e) => e.uri.queryParameters['page'], 'page', '2')
            .having((e) => e.responseHeaders['via'], 'via', 'test-filter'),
      ),
    );
  });

  test('broken JSON and an empty body stay format errors', () async {
    for (final broken in ['', '{oops', '{}']) {
      body = broken;
      await expectLater(client.fetchFreshReleases(), throwsFormatException);
    }
  });

  test('an HTML split manifest is a filter block', () async {
    const asset = ReleaseAsset(
      name: 'split.json',
      downloadUrl: _manifestUrl,
      size: 1,
    );
    const release = LibraryRelease(
      tag: 'v1',
      isPrerelease: false,
      isDraft: false,
      publishedAt: null,
      assets: [asset],
    );
    await expectLater(
      client.resolveSplitAsset(release, asset),
      blocked('github.com'),
    );
  });

  test(
    'an HTML patch manifest is a block, unretried, via both wrappers',
    () async {
      final wrappers = <GithubLibraryReleaseClient>[
        ReadableReleasesClient(
          client,
          readableSchema: 6,
          allowPrerelease: false,
        ),
        MirrorReleasesClient(client, fromVersion: null, allowPrerelease: false),
      ];
      for (final wrapper in wrappers) {
        requests = 0;
        await expectLater(
          wrapper.fetchManifest(_manifestUrl),
          blocked('github.com'),
        );
        expect(requests, 1);
      }
    },
  );

  test('a page that is not UTF-8 is a filter block too', () async {
    // windows-1255 bytes: an invalid UTF-8 sequence inside the page.
    body = <int>[...utf8.encode('<html>blocked '), 0xE7, 0xF1];
    await expectLater(client.fetchFreshReleases(), blocked('api.github.com'));

    body = <int>[0xE7, 0xF1];
    await expectLater(client.fetchFreshReleases(), throwsFormatException);
  });

  test('a filtered patch manifest stops the whole export', () async {
    final releases = jsonEncode([
      {
        'tag_name': 'v2-20261011',
        'prerelease': false,
        'draft': false,
        'published_at': '2026-10-11T00:00:00Z',
        'assets': [
          for (final name in [
            'patch-v1-v2.db.zst',
            'patch-v1-v2.db.zst.manifest.json',
          ])
            {
              'name': name,
              'browser_download_url': 'https://github.com/$name',
              'size': 1,
              'state': 'uploaded',
            },
        ],
      },
    ]);
    final httpClient = MockClient(
      (request) async => http.Response(
        request.url.host == 'api.github.com' ? releases : _html,
        200,
      ),
    );
    addTearDown(httpClient.close);
    final dir = await Directory.systemTemp.createTemp('html-export-');
    addTearDown(() => dir.delete(recursive: true));
    final exporter = LibraryMirrorExporter(
      client: RecentLibraryReleasesClient(httpClient: httpClient),
      httpClient: httpClient,
      supportedDbSchemaVersion: kSupportedDbSchemaVersion,
    );
    addTearDown(exporter.dispose);
    final warnings = <String>[];

    await expectLater(
      exporter.export(destDir: dir.path, onWarning: warnings.add),
      blocked('github.com'),
    );
    expect(warnings, isEmpty);
  });
}
