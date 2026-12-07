import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';
import 'package:test/test.dart';

import 'support.dart';

Map<String, dynamic> _platform(
  String os,
  String arch,
  String name, {
  int size = 5,
  int port = 41234,
}) =>
    {
      'os': os,
      'arch': arch,
      'name': name,
      'size': size,
      'minOs': '10',
      'port': port,
      'downloadUrl': '/svc/$name',
    };

Map<String, dynamic> _serviceJson() => {
      'pluginUid': 'acme.svc',
      'name': 'Acme',
      'detection': {'serviceId': 'acme.svc'},
      'current': {
        'serviceVersion': '1.2.0',
        'pluginVersion': '1.0.0',
        'serviceRange': {'min': '1.0.0', 'max': null},
        'platforms': [
          _platform('windows', 'x64', 'svc-win-x64.exe'),
          _platform('windows', 'arm64', 'svc-win-arm.exe'),
          _platform('macos', 'arm64', 'svc-mac.dmg'),
        ],
      },
    };

StorePlugin _plugin({bool hasService = true}) => StorePlugin.fromApi({
      'id': 'p1',
      'name': 'תוסף',
      'hasService': hasService,
      'version': '1.0.0',
    }, 'https://otzaria.test');

void main() {
  late Directory temp;
  setUp(() => temp = createTempDir());
  tearDown(() => deleteTempDir(temp));

  group('מודל', () {
    test('hasService נקרא מהאתר ושורד שמירה', () {
      expect(_plugin().hasService, isTrue);
      expect(_plugin(hasService: false).hasService, isFalse);
      final back = StorePlugin.fromJson(_plugin().toJson());
      expect(back.hasService, isTrue);
      expect(back.copyWith(filteredOut: true).hasService, isTrue);
    });

    test('טווח גרסאות', () {
      const open = ServiceRange(min: '1.2.0');
      expect(open.contains('1.2.0'), isTrue);
      expect(open.contains('1.1.9'), isFalse);
      expect(open.contains('9.0.0'), isTrue);
      const closed = ServiceRange(min: '1.0.0', max: '1.5.0');
      expect(closed.contains('1.5.0'), isTrue);
      expect(closed.contains('1.5.1'), isFalse);
      expect(closed.contains('1.x'), isFalse);
    });

    test('פרטי שירות פגומים נדחים', () {
      expect(PluginServiceInfo.fromApi('p1', {'current': {}}), isNull);
      final broken = _serviceJson()
        ..remove('detection')
        ..remove('pluginUid');
      expect(PluginServiceInfo.fromApi('p1', broken), isNull);
      expect(PluginServiceInfo.fromApi('p1', _serviceJson()), isNotNull);
    });
  });

  group('בחירת מתקין', () {
    final installers =
        PluginServiceInfo.fromApi('p1', _serviceJson())!.current.installers;

    test('ארכיטקטורה זהה קודמת, ו-arm64 נופל ל-x64', () {
      expect(
        PluginServiceInstaller.pick(installers, 'windows', arch: 'arm64')!.name,
        'svc-win-arm.exe',
      );
      final onlyX64 = [
        for (final file in installers)
          if (file.arch == 'x64') file,
      ];
      expect(
        PluginServiceInstaller.pick(onlyX64, 'windows', arch: 'arm64')!.name,
        'svc-win-x64.exe',
      );
      expect(PluginServiceInstaller.pick(installers, 'linux', arch: 'x64'),
          isNull);
    });

    test('סוגי קבצים לפי מערכת', () {
      expect(PluginServiceInstaller.supportsFile('a.exe', 'windows'), isTrue);
      expect(PluginServiceInstaller.supportsFile('a.dmg', 'windows'), isFalse);
      expect(PluginServiceInstaller.supportsFile('a.pkg', 'macos'), isTrue);
      expect(PluginServiceInstaller.supportsFile('a.exe', 'macos'), isFalse);
    });
  });

  group('הורדה למראה', () {
    late List<String> requested;
    late PluginStoreClient client;
    late PluginServiceMirror mirror;

    setUp(() {
      requested = [];
      client = PluginStoreClient(
        baseUrl: 'https://otzaria.test',
        client: MockClient((request) async {
          requested.add(request.url.path);
          if (request.url.path == '/api/service-plugins/p1') {
            return jsonResponse(_serviceJson());
          }
          if (request.url.path.startsWith('/svc/')) {
            return http.Response.bytes(
              utf8.encode('12345'),
              200,
              headers: {'content-type': 'application/octet-stream'},
            );
          }
          return jsonResponse({'code': 'not_found'}, status: 404);
        }),
      );
      mirror = PluginServiceMirror(PluginMirrorStore(temp.path));
    });

    Future<PluginServiceSyncOutcome> run(String os, {StorePlugin? plugin}) =>
        PluginServiceSync(client: client, mirror: mirror, hostOs: os)
            .sync([plugin ?? _plugin()]);

    test('Windows מוריד מתקיני Windows בלבד', () async {
      final outcome = await run('windows');
      expect(outcome.fetched, 2);
      expect(outcome.failed, isEmpty);
      expect(requested, contains('/svc/svc-win-x64.exe'));
      expect(requested, isNot(contains('/svc/svc-mac.dmg')));

      final info = (await mirror.load('p1'))!;
      expect(info.serviceId, 'acme.svc');
      expect(info.current.installers.map((f) => f.os).toSet(), {'windows'});
      for (final file in info.current.installers) {
        expect(await mirror.existingFile(file), isNotNull);
      }
    });

    test('macOS מוריד מתקיני macOS בלבד', () async {
      await run('macos');
      expect(requested, contains('/svc/svc-mac.dmg'));
      expect(requested.where((r) => r.contains('win')), isEmpty);
      final info = (await mirror.load('p1'))!;
      expect(info.current.installers.single.name, 'svc-mac.dmg');
    });

    test('סנכרון שני אינו מוריד שוב קובץ שקיים', () async {
      await run('windows');
      requested.clear();
      final outcome = await run('windows');
      expect(outcome.fetched, 0);
      expect(requested.where((r) => r.startsWith('/svc/')), isEmpty);
    });

    test('תוסף בלי שירות לא נוגע ברשת ומנקה שאריות', () async {
      await run('windows');
      requested.clear();
      await run('windows', plugin: _plugin(hasService: false));
      expect(requested, isEmpty);
      expect(await mirror.load('p1'), isNull);
    });

    test('האתר לא מכיר שירות (404) אינו כשל', () async {
      final other = StorePlugin.fromApi(
        {'id': 'zzz', 'name': 'ז', 'hasService': true, 'version': '1.0.0'},
        'https://otzaria.test',
      );
      final outcome = await run('windows', plugin: other);
      expect(outcome.failed, isEmpty);
      expect(outcome.fetched, 0);
    });

    test('כשל בהורדה נרשם ואינו זורק', () async {
      client = PluginStoreClient(
        baseUrl: 'https://otzaria.test',
        client: MockClient((request) async {
          if (request.url.path == '/api/service-plugins/p1') {
            return jsonResponse(_serviceJson());
          }
          return http.Response('boom', 500);
        }),
      );
      final outcome = await run('windows');
      expect(outcome.failed, ['תוסף']);
      final file = File(p.join(mirror.dirFor('p1'), 'service.json'));
      expect(file.existsSync(), isTrue);
    });

    test('סנכרון מלא לא מוחק המשך הורדה חלקית', () async {
      await run('windows');
      final partial = File(p.join(mirror.dirFor('p1'), 'x.download.part'))
        ..writeAsStringSync('abc');
      await run('windows');
      expect(partial.existsSync(), isTrue);
    });

    test('כשל בהורדה חדשה משאיר את המתקין הקודם', () async {
      await run('windows');
      final before = (await mirror.load('p1'))!.current.installers;
      final json = _serviceJson();
      for (final platform in (json['current'] as Map)['platforms'] as List) {
        (platform as Map)['downloadUrl'] = '/svc/v2-${platform['name']}';
      }
      client = PluginStoreClient(
        baseUrl: 'https://otzaria.test',
        client: MockClient((request) async {
          if (request.url.path == '/api/service-plugins/p1') {
            return jsonResponse(json);
          }
          return http.Response('boom', 500);
        }),
      );
      final outcome = await run('windows');
      expect(outcome.failed, ['תוסף']);
      final after = (await mirror.load('p1'))!.current.installers;
      expect(after.map((f) => f.localPath), before.map((f) => f.localPath));
      for (final file in after) {
        expect(await mirror.existingFile(file), isNotNull);
      }
    });

    test('שם עם סיומת זרה אינו יורד', () async {
      final json = _serviceJson();
      ((json['current'] as Map)['platforms'] as List).add(
        _platform('windows', 'x86', 'evil.exe:stream'),
      );
      client = PluginStoreClient(
        baseUrl: 'https://otzaria.test',
        client: MockClient((request) async {
          requested.add(request.url.path);
          if (request.url.path == '/api/service-plugins/p1') {
            return jsonResponse(json);
          }
          return http.Response.bytes(utf8.encode('12345'), 200);
        }),
      );
      await run('windows');
      expect(requested.where((r) => r.contains('evil')), isEmpty);
    });

    test('ביטול עוצר לפני הורדה', () async {
      final outcome = await PluginServiceSync(
        client: client,
        mirror: mirror,
        hostOs: 'windows',
      ).sync([_plugin()], isCancelled: () => true);
      expect(outcome.cancelled, isTrue);
      expect(requested, isEmpty);
    });
  });

  group('זיהוי מקומי', () {
    final info = PluginServiceInfo.fromApi('p1', _serviceJson())!;

    Future<ServiceDetection> detect(
      Future<http.Response> Function(http.Request) handler,
    ) =>
        PluginServiceDetector(client: MockClient(handler))
            .detect(info, hostOs: 'windows');

    test('שירות תואם', () async {
      final result = await detect((request) async {
        expect(request.url.host, '127.0.0.1');
        expect(request.url.port, 41234);
        expect(request.url.path, '/.well-known/otzaria-service');
        return jsonResponse({
          'protocolVersion': 1,
          'serviceId': 'acme.svc',
          'serviceVersion': '1.3.0',
        });
      });
      expect(result.status, ServiceDetectionStatus.compatible);
      expect(result.version, '1.3.0');
    });

    test('גרסה ישנה מדי', () async {
      final old = PluginServiceInfo.fromApi(
        'p1',
        _serviceJson()
          ..['current']['serviceRange'] = {'min': '2.0.0', 'max': null},
      )!;
      final result = await PluginServiceDetector(
        client: MockClient((_) async => jsonResponse({
              'protocolVersion': 1,
              'serviceId': 'acme.svc',
              'serviceVersion': '1.3.0',
            })),
      ).detect(old, hostOs: 'windows');
      expect(result.status, ServiceDetectionStatus.incompatible);
    });

    test('שירות אחר, פרוטוקול זר או כשל — לא מזוהה', () async {
      for (final body in [
        {'protocolVersion': 1, 'serviceId': 'other', 'serviceVersion': '1.3.0'},
        {
          'protocolVersion': 2,
          'serviceId': 'acme.svc',
          'serviceVersion': '1.3.0'
        },
      ]) {
        expect((await detect((_) async => jsonResponse(body))).status,
            ServiceDetectionStatus.unknown);
      }
      expect(
        (await detect((_) async => throw const SocketException('refused')))
            .status,
        ServiceDetectionStatus.unknown,
      );
      expect(
        (await detect((_) async => http.Response('x' * 5000, 200))).status,
        ServiceDetectionStatus.unknown,
      );
    });
  });
}
