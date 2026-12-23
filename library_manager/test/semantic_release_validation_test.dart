import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const tag = 'v30-20260930165019';
  const name = 'otzaria-vectors-test-v30-base.manifest.json';
  final digest = List.filled(64, '1').join();
  late Directory temporary;
  late String mirror;
  late File existing;

  Map<String, Object?> asset() => {
    'name': name,
    'size': 100,
    'digest': 'sha256:$digest',
  };
  Map<String, Object?> release() => {
    'tag_name': '${fixtureModel.prefix}$tag',
    'assets': [asset()],
  };

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('semantic-validation-');
    mirror = p.join(temporary.path, 'mirror');
    existing = File(p.join(mirror, SemanticSearchAssets.manifestFileName));
    await existing.parent.create(recursive: true);
    await existing.writeAsString('existing mirror must survive');
    await storeCatalog(mirror);
  });
  tearDown(() async => temporary.delete(recursive: true));

  Future<void> rejectMetadata(Object? response, {int status = 200}) async {
    var calls = 0;
    final client = apiOnlyClient((request) async {
      calls++;
      expect(request.url.host, 'api.github.com');
      return http.Response(jsonEncode(response), status);
    });
    addTearDown(client.close);
    final assets = SemanticSearchAssets(httpClient: client);
    addTearDown(assets.dispose);
    await expectLater(
      assets.peekPending(mirrorDir: mirror, libraryTag: tag),
      throwsFormatException,
    );
    expect(calls, 1);
    expect(await existing.readAsString(), 'existing mirror must survive');
  }

  for (final status in [401, 403, 429, 500, 503]) {
    test('HTTP $status cannot prove the semantic mirror is current', () async {
      await rejectMetadata(release(), status: status);
    });
  }

  test('sync מציין את קוד ה-HTTP בהודעת הכשל', () async {
    final client = apiOnlyClient((_) async => http.Response('{}', 403));
    addTearDown(client.close);
    final assets = SemanticSearchAssets(httpClient: client);
    addTearDown(assets.dispose);
    await expectLater(
      assets.sync(mirrorDir: mirror, libraryTag: tag),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('HTTP 403'),
        ),
      ),
    );
  });

  final downloadable = {
    ...asset(),
    'browser_download_url':
        'https://github.com/Otzaria/SeforimLibrary/releases/download/${fixtureModel.prefix}$tag/$name',
  };
  final malformedForSync = <String, List<Object?>>{
    'duplicate assets': [downloadable, downloadable],
    'traversal name beside the manifest': [
      downloadable,
      {'name': '../segment.oxv', 'size': 3},
    ],
    'negative size beside the manifest': [
      downloadable,
      {'name': 'segment.oxv', 'size': -1},
    ],
    'non-record beside the manifest': [downloadable, 'file'],
  };
  for (final entry in malformedForSync.entries) {
    test('sync rejects ${entry.key} before downloading the manifest', () async {
      var calls = 0;
      final client = apiOnlyClient((request) async {
        calls++;
        expect(request.url.host, 'api.github.com');
        return http.Response(
          jsonEncode({...release(), 'assets': entry.value}),
          200,
        );
      });
      addTearDown(client.close);
      final assets = SemanticSearchAssets(httpClient: client);
      addTearDown(assets.dispose);
      await expectLater(
        assets.sync(mirrorDir: mirror, libraryTag: tag),
        throwsFormatException,
      );
      expect(calls, 1);
      expect(await existing.readAsString(), 'existing mirror must survive');
    });
  }

  test(
    'sync rejects conflicting release digests before the manifest',
    () async {
      var calls = 0;
      final client = apiOnlyClient((request) async {
        calls++;
        expect(request.url.host, 'api.github.com');
        return http.Response(
          jsonEncode({
            ...release(),
            'body': '$name ${List.filled(64, '2').join()}',
            'assets': [downloadable],
          }),
          200,
        );
      });
      addTearDown(client.close);
      final assets = SemanticSearchAssets(httpClient: client);
      addTearDown(assets.dispose);
      await expectLater(
        assets.sync(mirrorDir: mirror, libraryTag: tag),
        throwsFormatException,
      );
      expect(calls, 1);
    },
  );

  test(
    'sync reports an unpublished vectors release as not published',
    () async {
      final client = apiOnlyClient((_) async => http.Response('', 404));
      addTearDown(client.close);
      final assets = SemanticSearchAssets(httpClient: client);
      addTearDown(assets.dispose);
      await expectLater(
        assets.sync(mirrorDir: mirror, libraryTag: tag),
        throwsA(
          isA<SemanticNotPublishedException>()
              .having((e) => e.version, 'version', 30)
              .having(
                (e) => '$e',
                'message',
                AppL10n.strings.libraryDomain.semanticNotPublishedYet(30),
              ),
        ),
      );
    },
  );

  test('a release without a vectors manifest is not published yet', () async {
    final client = apiOnlyClient(
      (request) async => http.Response(
        jsonEncode(
          request.url.path.endsWith('/releases')
              ? const <Object>[]
              : {'tag_name': '${fixtureModel.prefix}$tag', 'assets': []},
        ),
        200,
      ),
    );
    addTearDown(client.close);
    final assets = SemanticSearchAssets(httpClient: client);
    addTearDown(assets.dispose);
    expect(
      await assets.peekPending(mirrorDir: mirror, libraryTag: tag),
      isFalse,
    );
    expect(assets.peekedNotPublished, 30);
    await expectLater(
      assets.sync(mirrorDir: mirror, libraryTag: tag),
      throwsA(isA<SemanticNotPublishedException>()),
    );
  });

  test(
    'two manifests or an HTTP 504 stay failures, not "not published"',
    () async {
      final twoManifests = {
        ...release(),
        'assets': [
          asset(),
          {...asset(), 'name': 'otzaria-vectors-other-v30-base.manifest.json'},
        ],
      };
      for (final response in [
        http.Response(jsonEncode(twoManifests), 200),
        http.Response('', 504),
      ]) {
        final client = apiOnlyClient((_) async => response);
        addTearDown(client.close);
        final assets = SemanticSearchAssets(httpClient: client);
        addTearDown(assets.dispose);
        await expectLater(
          assets.peekPending(mirrorDir: mirror, libraryTag: tag),
          throwsFormatException,
        );
        expect(assets.peekedNotPublished, isNull);
        await expectLater(
          assets.sync(mirrorDir: mirror, libraryTag: tag),
          throwsFormatException,
        );
      }
    },
  );

  for (final value in [null, [], 'text', 1, {}]) {
    test(
      'non-release metadata $value fails without replacing the mirror',
      () async {
        await rejectMetadata(value);
      },
    );
  }

  test(
    'metadata for a different library tag cannot announce an update',
    () async {
      await rejectMetadata({
        ...release(),
        'tag_name': '${fixtureModel.prefix}v31-other',
      });
    },
  );

  for (final value in [null, {}, 'assets']) {
    test('missing or invalid asset list $value fails closed', () async {
      await rejectMetadata({...release(), 'assets': value});
    });
  }

  final invalidAssets = <String, Object?>{
    'not a record': 'file',
    'missing name': {'size': 100},
    'non-string name': {'name': 42, 'size': 100},
    'traversal name': {'name': '../$name', 'size': 100},
    'backslash name': {'name': 'folder\\$name', 'size': 100},
    'missing size': {'name': name},
    'negative size': {...asset(), 'size': -1},
    'fractional size': {...asset(), 'size': 1.5},
    'text size': {...asset(), 'size': '100'},
    'missing digest': {'name': name, 'size': 100},
    'invalid digest': {...asset(), 'digest': 'sha256:not-a-hash'},
  };
  for (final entry in invalidAssets.entries) {
    test('${entry.key} is rejected before any asset request', () async {
      await rejectMetadata({
        ...release(),
        'assets': [entry.value],
      });
    });
  }

  test(
    'duplicate assets are rejected rather than silently replacing entries',
    () async {
      await rejectMetadata({
        ...release(),
        'assets': [asset(), asset()],
      });
    },
  );
  test('multiple vector manifests cannot be chosen arbitrarily', () async {
    await rejectMetadata({
      ...release(),
      'assets': [
        asset(),
        {...asset(), 'name': 'otzaria-vectors-other.manifest.json'},
      ],
    });
  });
  test('release notes and GitHub digest must agree', () async {
    await rejectMetadata({
      ...release(),
      'body': '$name ${List.filled(64, '2').join()}',
    });
  });

  final prefix =
      'https://github.com/Otzaria/SeforimLibrary/releases/download/${fixtureModel.prefix}$tag';
  final urls = {
    'HTTP': '${prefix.replaceFirst('https:', 'http:')}/$name',
    'wrong host': 'https://example.com/$name',
    'wrong repository':
        '${prefix.replaceFirst('SeforimLibrary', 'Other')}/$name',
    'wrong release': '${prefix.replaceFirst(tag, 'v31-other')}/$name',
    'query': '$prefix/$name?download=1',
    'fragment': '$prefix/$name#file',
    'credentials':
        '${prefix.replaceFirst('github.com', 'user@github.com')}/$name',
    'nested path': '$prefix/subfolder/$name',
    'encoded slash': '$prefix/sub%2F$name',
  };
  for (final entry in urls.entries) {
    test(
      '${entry.key} URL cannot redirect a semantic manifest download',
      () async {
        var calls = 0;
        final client = apiOnlyClient((request) async {
          calls++;
          expect(
            request.url.host,
            'api.github.com',
            reason: 'invalid URL must not be requested',
          );
          return http.Response(
            jsonEncode({
              ...release(),
              'assets': [
                {...asset(), 'browser_download_url': entry.value},
              ],
            }),
            200,
          );
        });
        addTearDown(client.close);
        final assets = SemanticSearchAssets(httpClient: client);
        addTearDown(assets.dispose);
        await expectLater(
          assets.sync(mirrorDir: mirror, libraryTag: tag),
          throwsFormatException,
        );
        expect(calls, 1);
        expect(await existing.readAsString(), 'existing mirror must survive');
        expect(
          await temporary
              .list(recursive: true)
              .where((entity) => entity is File)
              .length,
          // semantic.json and the catalogue stored beside it.
          2,
        );
      },
    );
  }

  test(
    'cancellation after metadata prevents requesting the manifest',
    () async {
      var cancelled = false;
      final client = apiOnlyClient((_) async {
        cancelled = true;
        return http.Response(
          jsonEncode({
            ...release(),
            'assets': [
              {...asset(), 'browser_download_url': '$prefix/$name'},
            ],
          }),
          200,
        );
      });
      addTearDown(client.close);
      final assets = SemanticSearchAssets(httpClient: client);
      addTearDown(assets.dispose);
      await expectLater(
        assets.sync(
          mirrorDir: mirror,
          libraryTag: tag,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<PatchDownloadCancelled>()),
      );
      expect(await existing.readAsString(), 'existing mirror must survive');
    },
  );
}
