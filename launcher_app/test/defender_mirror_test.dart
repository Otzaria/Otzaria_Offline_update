import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:launcher_app/src/defender/defender_mirror.dart';
import 'package:launcher_app/src/defender/defender_models.dart';
import 'package:launcher_app/src/defender/defender_online_client.dart';
import 'package:launcher_app/src/defender/defender_signature.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'test_support.dart';

/// גוף הקבצים בשרת המדומה אינו EXE אמיתי; הבדיקה עצמה נבחנת לבד.
class _FakeVerifier extends DefenderVerifier {
  String? reject;
  final checked = <({String name, String version, bool strict})>[];

  final signedAt = DateTime.utc(2026, 12, 12, 9, 30);

  @override
  Future<DefenderCheck> check(
    String path, {
    required String fileName,
    required String version,
    bool strict = true,
  }) async {
    checked.add((name: fileName, version: version, strict: strict));
    return DefenderCheck(failure: reject, signedAt: signedAt);
  }
}

class _EvilOnline extends DefenderOnlineClient {
  @override
  Future<DefenderLatest> resolveLatest(
    DefenderArch arch, {
    bool Function()? isCancelled,
  }) async =>
      DefenderLatest(
        arch: arch,
        url: Uri.parse('https://evil.example/mpam-fe.exe'),
        version: '1.465.64.0',
      );
}

class _Server {
  final versions = {
    DefenderArch.x64: '1.465.64.0',
    DefenderArch.arm64: '1.465.64.0',
  };
  final deltas = {
    DefenderArch.x64: '1.465.67.0',
    DefenderArch.arm64: '1.465.67.0',
  };
  String engine = '1.1.26110.6';

  /// מתווסף לגוף החבילה המלאה, כדי להבחין בין שתי הורדות של אותה גרסה.
  String fullExtra = '';
  final requests = <Uri>[];
  final failing = <DefenderArch>{};
  bool failDeltaContent = false;

  int get downloads =>
      requests.where((u) => u.path.endsWith('mpam-fe.exe')).length;
  int get deltaDownloads =>
      requests.where((u) => u.path.endsWith('mpam-d.exe')).length;

  Uri get lastDeltaQuery =>
      requests.lastWhere((u) => u.queryParameters.containsKey('avdelta'));

  static String baseOf(String version) =>
      '${version.split('.').take(2).join('.')}.0.0';

  static List<int> bodyOf(DefenderArch arch, String version) =>
      utf8.encode('mpam-${arch.name}-$version');

  static List<int> deltaBodyOf(DefenderArch arch, String version) =>
      utf8.encode('mpam-d-${arch.name}-$version');

  Future<http.Response> handle(http.Request request) async {
    final u = request.url;
    requests.add(u);
    if (u.host == 'go.microsoft.com') {
      return http.Response('', 302, headers: {
        'location': Uri.https(
          'definitionupdates.microsoft.com',
          '/packages',
          u.queryParameters,
        ).toString(),
      });
    }
    if (u.path == '/packages') {
      final arch = u.queryParameters['arch']!;
      final key = DefenderArch.tryParse(arch)!;
      final wire = arch == 'x64' ? 'amd64' : arch;
      final asked = u.queryParameters['avdelta'];
      if (asked != null &&
          asked == baseOf(versions[key]!) &&
          u.queryParameters['eng'] == engine) {
        return http.Response('', 302, headers: {
          'location': '/packages/content/mpam-d.exe?packageType=Signatures'
              '&packageVersion=${deltas[key]}&arch=$wire',
        });
      }
      return http.Response('', 302, headers: {
        'location': '/packages/content/mpam-fe.exe?packageType=Signatures'
            '&packageVersion=${versions[key]}&arch=$wire'
            '&engineVersion=$engine',
      });
    }
    final arch = u.queryParameters['arch'] == 'arm64'
        ? DefenderArch.arm64
        : DefenderArch.x64;
    if (failing.contains(arch) ||
        (failDeltaContent && u.path.endsWith('mpam-d.exe'))) {
      return http.Response('no', 500);
    }
    final version = u.queryParameters['packageVersion']!;
    return http.Response.bytes(
      u.path.endsWith('mpam-d.exe')
          ? deltaBodyOf(arch, version)
          : [...bodyOf(arch, version), ...utf8.encode(fullExtra)],
      200,
    );
  }
}

void main() {
  late Directory temp;
  late String dir;
  late _Server server;
  late DateTime now;
  late DefenderMirror mirror;
  late _FakeVerifier verifier;

  DefenderMirror build(http.Client client) => DefenderMirror(
        defenderDir: dir,
        httpClient: client,
        verifier: verifier,
        clock: () => now,
      );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('defender-mirror-test');
    dir = p.join(temp.path, 'mirror', 'defender');
    server = _Server();
    verifier = _FakeVerifier();
    now = DateTime.utc(2026, 12, 12, 10);
    mirror = build(MockClient(server.handle));
  });

  tearDown(() async {
    mirror.dispose();
    await deleteTempDir(temp);
  });

  bool never() => false;

  group('DefenderOnlineClient', () {
    test('מעקב אחרי הפניות, כולל Location יחסי', () async {
      final client = DefenderOnlineClient(
        httpClient: MockClient(server.handle),
      );
      final latest = await client.resolveLatest(DefenderArch.arm64);
      expect(latest.version, '1.465.64.0');
      expect(latest.engineVersion, '1.1.26110.6');
      expect(latest.url.host, 'definitionupdates.microsoft.com');
      expect(latest.url.queryParameters['arch'], 'arm64');
      expect(server.downloads, 0);
      expect(server.requests.first.queryParameters['arch'], 'arm64');
    });

    test('resolveDelta: mpam-d חדש מוחזר, וחבילה אחרת — null', () async {
      final client = DefenderOnlineClient(
        httpClient: MockClient(server.handle),
      );
      final delta = await client.resolveDelta(
        DefenderArch.x64,
        baseVersion: '1.465.0.0',
        engineVersion: '1.1.26110.6',
      );
      expect(delta!.version, '1.465.67.0');
      expect(delta.url.path, endsWith('mpam-d.exe'));
      expect(server.deltaDownloads, 0);

      final none = await client.resolveDelta(
        DefenderArch.x64,
        baseVersion: '1.464.0.0',
        engineVersion: '1.1.26110.6',
      );
      expect(none, isNull);
      final oldEngine = await client.resolveDelta(
        DefenderArch.x64,
        baseVersion: '1.465.0.0',
        engineVersion: '1.1.26000.1',
      );
      expect(oldEngine, isNull);
      expect(server.downloads, 0);
    });

    test('הפניה שאינה https נדחית', () async {
      final client = DefenderOnlineClient(
        httpClient: MockClient((_) async => http.Response('', 302,
            headers: {'location': 'http://evil.example/mpam-fe.exe'})),
      );
      await expectLater(
        client.resolveLatest(DefenderArch.x64),
        throwsA(isA<DefenderException>()),
      );
    });

    test('לולאת הפניות נעצרת אחרי מספר קצוב של קפיצות', () async {
      var calls = 0;
      final client = DefenderOnlineClient(
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('', 302, headers: {'location': '/again'});
        }),
      );
      await expectLater(
        client.resolveLatest(DefenderArch.x64),
        throwsA(isA<DefenderException>()),
      );
      expect(calls, DefenderOnlineClient.maxRedirects);
    });

    test('סטטוס שגיאה ללא הפניה נזרק', () async {
      final client = DefenderOnlineClient(
        httpClient: MockClient((_) async => http.Response('', 404)),
      );
      await expectLater(
        client.resolveLatest(DefenderArch.x64),
        throwsA(isA<DefenderException>()),
      );
    });

    test('הפניה לאתר שאינו של מיקרוסופט נדחית, גם ב-https', () async {
      for (final host in ['evil.example', 'microsoft.com.evil.example']) {
        final client = DefenderOnlineClient(
          httpClient: MockClient((_) async => http.Response('', 302,
              headers: {'location': 'https://$host/mpam-fe.exe'})),
        );
        await expectLater(
          client.resolveLatest(DefenderArch.x64),
          throwsA(
            isA<DefenderException>().having(
              (e) => e.message,
              'message',
              AppL10n.strings.defender.untrustedHost(host),
            ),
          ),
        );
      }
      expect(
        DefenderOnlineClient.isMicrosoftHost(
          Uri.parse('https://definitionupdates.microsoft.com/x'),
        ),
        isTrue,
      );
      expect(
        DefenderOnlineClient.isMicrosoftHost(
          Uri.parse('https://notmicrosoft.com/x'),
        ),
        isFalse,
      );
    });

    test('503 ופסק זמן — ניסיון חוזר, ואז הצלחה', () async {
      var calls = 0;
      final client = DefenderOnlineClient(
        retryDelay: Duration.zero,
        timeout: const Duration(milliseconds: 50),
        httpClient: MockClient((request) async {
          calls++;
          if (calls == 1) return http.Response('', 503);
          if (calls == 2) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
          return server.handle(request);
        }),
      );
      final latest = await client.resolveLatest(DefenderArch.x64);
      expect(latest.version, '1.465.64.0');
      expect(calls, 2 + 2, reason: 'שני כישלונות ושתי הפניות');
    });

    test('ניתוק (ClientException) — ניסיון חוזר', () async {
      var calls = 0;
      final client = DefenderOnlineClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((request) async {
          calls++;
          if (calls == 1) throw http.ClientException('reset');
          return server.handle(request);
        }),
      );
      expect(
        (await client.resolveLatest(DefenderArch.x64)).version,
        '1.465.64.0',
      );
    });

    test('ביטול בזמן בקשה תקועה — נעצר בלי לחכות לפסק הזמן', () async {
      var cancelled = false;
      final client = DefenderOnlineClient(
        timeout: const Duration(minutes: 5),
        httpClient: MockClient((_) async {
          cancelled = true;
          await Future<void>.delayed(const Duration(minutes: 10));
          return http.Response('', 302);
        }),
      );
      final watch = Stopwatch()..start();
      await expectLater(
        client.resolveLatest(DefenderArch.x64, isCancelled: () => cancelled),
        throwsA(isA<DefenderCancelled>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('שלושה כישלונות — הכישלון האחרון חוזר', () async {
      var calls = 0;
      final client = DefenderOnlineClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('', 503);
        }),
      );
      await expectLater(
        client.resolveLatest(DefenderArch.x64),
        throwsA(isA<DefenderException>()),
      );
      expect(calls, DefenderOnlineClient.maxAttempts);
    });

    test('418 (חסימה של מסנן) אינו מנוסה שוב', () async {
      var calls = 0;
      final client = DefenderOnlineClient(
        retryDelay: Duration.zero,
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('', 418);
        }),
      );
      await expectLater(
        client.resolveLatest(DefenderArch.x64),
        throwsA(isA<Exception>()),
      );
      expect(calls, 1);
    });

    test('ביטול בזמן ההמתנה לניסיון חוזר — נעצר מיד', () async {
      var cancelled = false;
      final client = DefenderOnlineClient(
        retryDelay: const Duration(minutes: 5),
        httpClient: MockClient((_) async {
          cancelled = true;
          return http.Response('', 503, headers: {'retry-after': '20'});
        }),
      );
      final watch = Stopwatch()..start();
      await expectLater(
        client.resolveLatest(DefenderArch.x64, isCancelled: () => cancelled),
        throwsA(isA<DefenderCancelled>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });

  group('compareDefenderVersions', () {
    test('השוואה מספרית ולא לקסיקוגרפית', () {
      expect(compareDefenderVersions('1.465.64.0', '1.465.9.0'), 1);
      expect(compareDefenderVersions('1.9.0.0', '1.10.0.0'), -1);
      expect(compareDefenderVersions('1.465.64', '1.465.64.0'), 0);
    });
  });

  group('isDue', () {
    DefenderPackage pkg(DefenderArch arch) => DefenderPackage(
          arch: arch,
          version: '1.465.64.0',
          file: DefenderPackage.relativeFile(arch, '1.465.64.0'),
          sizeBytes: 5,
          sha256: 'ab',
          downloadedAt: DateTime.utc(2026, 12, 1),
        );

    bool due({
      DefenderMetadata? metadata,
      Set<DefenderArch> archs = const {DefenderArch.x64},
      required DateTime at,
    }) =>
        DefenderMirror.isDue(metadata: metadata, archs: archs, now: at);

    DefenderMetadata meta(DateTime? checked, [Set<DefenderArch>? archs]) =>
        DefenderMetadata(
          checkedAt: checked,
          packages: {
            for (final a in archs ?? {DefenderArch.x64}) a: pkg(a),
          },
        );

    test('בלי מטא-דאטה — מגיע', () {
      expect(due(at: DateTime(2026, 12, 12)), isTrue);
    });

    test('ארכיטקטורה נבחרת שחסרה — מגיע גם כשנבדק הרגע', () {
      final at = DateTime(2026, 12, 12, 12);
      expect(
        due(
          metadata: meta(at),
          archs: {DefenderArch.x64, DefenderArch.arm64},
          at: at,
        ),
        isTrue,
      );
    });

    test('checkedAt חסר או בעתיד — מגיע', () {
      final at = DateTime(2026, 12, 12, 12);
      expect(due(metadata: meta(null), at: at), isTrue);
      expect(
        due(metadata: meta(at.add(const Duration(days: 1))), at: at),
        isTrue,
      );
    });

    test('פעם ביום קלנדרי: 23:50 אתמול — מגיע', () {
      final checked = DateTime(2026, 12, 11, 23, 50);
      final at = DateTime(2026, 12, 12, 0, 10);
      expect(due(metadata: meta(checked), at: at), isTrue);
    });

    test('אותו יום קלנדרי — לא מגיע', () {
      final checked = DateTime(2026, 12, 12, 0, 5);
      final at = DateTime(2026, 12, 12, 23, 50);
      expect(due(metadata: meta(checked), at: at), isFalse);
    });

    test('בלי קשר להגדרת התקופה: למחרת תמיד מגיע', () {
      final checked = DateTime(2026, 12, 12, 12);
      expect(
        due(metadata: meta(checked), at: DateTime(2026, 12, 13, 1)),
        isTrue,
      );
    });

    test('mayDownloadFull: אין חבילה, או שהמרווח עבר', () {
      final package = pkg(DefenderArch.x64);
      expect(DefenderMirror.mayDownloadFull(null, 7, DateTime(2026, 12, 2)),
          isTrue);
      final at = package.downloadedAt.toLocal();
      expect(
        DefenderMirror.mayDownloadFull(
            package, 7, DateTime(at.year, at.month, at.day + 6, 12)),
        isFalse,
      );
      expect(
        DefenderMirror.mayDownloadFull(
            package, 7, DateTime(at.year, at.month, at.day + 7, 1)),
        isTrue,
      );
    });
  });

  test('defender.json שאינו UTF-8 תקין — load מחזיר null ולא זורק', () async {
    await Directory(dir).create(recursive: true);
    await File(p.join(dir, DefenderMetadata.fileName))
        .writeAsBytes([0x7b, 0xff, 0xfe, 0x7d]);
    expect(await mirror.load(), isNull);
  });

  group('sync', () {
    Future<DefenderPackage> package(
            [DefenderArch arch = DefenderArch.x64]) async =>
        (await mirror.load())!.packages[arch]!;

    List<String> versionDirs() => Directory(p.join(dir, 'files', 'x64'))
        .listSync()
        .map((e) => p.basename(e.path))
        .toList()
      ..sort();

    test('מוריד מלאה ויומי, כותב מטא-דאטה עם sha, וטוען בחזרה', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final loaded = (await mirror.load())!;
      final full = loaded.packages[DefenderArch.x64]!;
      final body = _Server.bodyOf(DefenderArch.x64, '1.465.64.0');
      expect(full.version, '1.465.64.0');
      expect(full.engineVersion, '1.1.26110.6');
      expect(full.sizeBytes, body.length);
      expect(full.sha256, sha256.convert(body).toString());
      expect(full.file, 'files/x64/1.465.64.0/mpam-fe.exe');
      expect(loaded.checkedAt, now);
      expect(File(full.pathIn(dir)!).existsSync(), isTrue);
      expect(loaded.packages.containsKey(DefenderArch.arm64), isFalse);

      final delta = full.delta!;
      final deltaBody = _Server.deltaBodyOf(DefenderArch.x64, '1.465.67.0');
      expect(delta.version, '1.465.67.0');
      expect(delta.file, 'files/x64/1.465.67.0/mpam-d.exe');
      expect(delta.sizeBytes, deltaBody.length);
      expect(delta.sha256, sha256.convert(deltaBody).toString());
      expect(File(delta.pathIn(dir)!).existsSync(), isTrue);
      expect(full.deltaFrozen, isFalse);
      expect(versionDirs(), ['1.465.64.0', '1.465.67.0']);
    });

    test('השאילתה לעדכון יומי משתמשת במנוע ובבסיס של החבילה שבכונן', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final query = server.lastDeltaQuery;
      expect(query.queryParameters['eng'], '1.1.26110.6');
      expect(query.queryParameters['avdelta'], '1.465.0.0');
      expect(query.queryParameters['asdelta'], '1.465.0.0');
      expect(query.queryParameters['arch'], 'x64');
    });

    test('אותה גרסה כבר בכונן — לא נשלחת בקשת הורדה', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      expect(server.downloads, 1);
      expect(server.deltaDownloads, 1);

      now = now.add(const Duration(days: 8));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.downloads, 1);
      expect(server.deltaDownloads, 1);
      expect((await mirror.load())!.checkedAt, now);
    });

    test('גרסה מלאה חדשה באותו בסיס ומנוע — החבילה נשארת גם אחרי המרווח',
        () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.465.70.0';
      now = now.add(const Duration(days: 30));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.downloads, 1);
      expect((await package()).version, '1.465.64.0');
    });

    test('עדכון יומי חדש מחליף את הישן', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.deltas[DefenderArch.x64] = '1.465.70.0';
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final delta = (await package()).delta!;
      expect(delta.version, '1.465.70.0');
      expect(server.deltaDownloads, 2);
      expect(versionDirs(), ['1.465.64.0', '1.465.70.0']);
      expect((await package()).deltaFrozen, isFalse);
    });

    test('כל קובץ נבדק עם שמו וגרסתו לפני שהוא נרשם', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      expect(verifier.checked, [
        (name: 'mpam-fe.exe', version: '1.465.64.0', strict: false),
        (name: 'mpam-d.exe', version: '1.465.67.0', strict: false),
      ]);
    });

    test('מועד החתימה של כל קובץ נשמר בכונן ונקרא ממנו', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      final saved = (await mirror.load())!.packages[DefenderArch.x64]!;
      expect(saved.signedAt, verifier.signedAt);
      expect(saved.delta!.signedAt, verifier.signedAt);
      expect(saved.newestSignedAt, verifier.signedAt);
    });

    test('כתובת הורדה שאינה של מיקרוסופט — לא יורדת', () async {
      final requests = <Uri>[];
      final evil = DefenderMirror(
        defenderDir: dir,
        httpClient: MockClient((request) async {
          requests.add(request.url);
          return http.Response('MZ', 200);
        }),
        online: _EvilOnline(),
        verifier: verifier,
        clock: () => now,
      );
      addTearDown(evil.dispose);
      await expectLater(
        evil.sync(
          archs: {DefenderArch.x64},
          refreshDays: 7,
          isCancelled: never,
        ),
        throwsA(isA<DefenderException>()),
      );
      expect(requests, isEmpty);
      expect(await evil.load(), isNull);
    });

    test('קובץ שנדחה בבדיקה — נמחק, לא נרשם, וה-checkedAt לא מתקדם', () async {
      verifier.reject = AppL10n.strings.defender.notExecutable;
      await expectLater(
        mirror.sync(
          archs: {DefenderArch.x64},
          refreshDays: 7,
          isCancelled: never,
        ),
        throwsA(
          isA<DefenderException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.defender.downloadRejected(
              AppL10n.strings.defender.notExecutable,
            ),
          ),
        ),
      );
      expect(await mirror.load(), isNull);
      expect(
        File(p.join(dir, 'files', 'x64', '1.465.64.0', 'mpam-fe.exe'))
            .existsSync(),
        isFalse,
      );
    });

    test('אותה גרסה עם מנוע חדש שנדחתה — הקובץ התקין שבכונן נשאר', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      final before = await package();
      final path = before.pathIn(dir)!;
      final bytes = await File(path).readAsBytes();
      server.engine = '1.1.26120.1';
      now = now.add(const Duration(days: 9));
      verifier.reject = AppL10n.strings.defender.notExecutable;

      await expectLater(
        mirror.sync(
          archs: {DefenderArch.x64},
          refreshDays: 7,
          isCancelled: never,
        ),
        throwsA(isA<DefenderException>()),
      );

      expect(await File(path).readAsBytes(), bytes);
      expect(File('$path.next').existsSync(), isFalse);
      final after = await package();
      expect(after.version, before.version);
      expect(after.engineVersion, before.engineVersion);
      expect(after.sha256, before.sha256);
    });

    test('אותה גרסה עם מנוע חדש שעברה — מחליפה את הקובץ', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      final path = (await package()).pathIn(dir)!;
      server.engine = '1.1.26120.1';
      server.fullExtra = '-rebuilt';
      now = now.add(const Duration(days: 9));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final fresh = [
        ..._Server.bodyOf(DefenderArch.x64, '1.465.64.0'),
        ...utf8.encode('-rebuilt'),
      ];
      final after = await package();
      expect(after.engineVersion, '1.1.26120.1');
      expect(await File(path).readAsBytes(), fresh);
      expect(after.sha256, sha256.convert(fresh).toString());
      expect(File('$path.next').existsSync(), isFalse);
    });

    test('שרת שמחזיר רגע חבילה ישנה — החדשה שבכונן לא מוחלפת', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.464.90.0';
      server.engine = '1.1.26000.1';
      now = now.add(const Duration(days: 30));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.downloads, 1);
      expect((await package()).version, '1.465.64.0');
    });

    test('עדכון יומי ישן מזה שבכונן — לא מחליף אותו', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.deltas[DefenderArch.x64] = '1.465.66.0';
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.deltaDownloads, 1);
      expect((await package()).delta!.version, '1.465.67.0');
      expect(versionDirs(), ['1.465.64.0', '1.465.67.0']);
    });

    test('עדכון יומי שאינו חדש מהחבילה המלאה — לא יורד', () async {
      server.deltas[DefenderArch.x64] = '1.465.64.0';
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.deltaDownloads, 0);
      expect((await package()).delta, isNull);
    });

    test('בסיס חדש לפני המרווח: החבילה נשארת, היומי קפוא והישן נשמר', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.466.1.0';
      server.deltas[DefenderArch.x64] = '1.466.2.0';
      now = now.add(const Duration(days: 3));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final kept = await package();
      expect(server.downloads, 1);
      expect(server.deltaDownloads, 1);
      expect(kept.version, '1.465.64.0');
      expect(kept.delta!.version, '1.465.67.0');
      expect(kept.deltaFrozen, isTrue);
      expect(server.lastDeltaQuery.queryParameters['avdelta'], '1.465.0.0');
      expect(File(kept.delta!.pathIn(dir)!).existsSync(), isTrue);
      expect((await mirror.load())!.checkedAt, now);
    });

    test('מנוע חדש לפני המרווח: כמו בסיס חדש — קפוא', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.engine = '1.1.26120.1';
      now = now.add(const Duration(days: 1));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(server.downloads, 1);
      expect((await package()).deltaFrozen, isTrue);
      expect((await package()).delta!.version, '1.465.67.0');
    });

    test('בסיס חדש והמרווח עבר: חבילה חדשה, היומי הישן נמחק ונלקח חדש',
        () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.466.1.0';
      server.deltas[DefenderArch.x64] = '1.466.2.0';
      now = now.add(const Duration(days: 7));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final next = await package();
      expect(server.downloads, 2);
      expect(next.version, '1.466.1.0');
      expect(next.delta!.version, '1.466.2.0');
      expect(next.deltaFrozen, isFalse);
      expect(server.lastDeltaQuery.queryParameters['avdelta'], '1.466.0.0');
      expect(versionDirs(), ['1.466.1.0', '1.466.2.0']);
    });

    test('מנוע חדש והמרווח עבר: חבילה חדשה ויומי חדש', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.engine = '1.1.26120.1';
      server.deltas[DefenderArch.x64] = '1.465.80.0';
      now = now.add(const Duration(days: 9));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      final next = await package();
      expect(server.downloads, 2);
      expect(next.engineVersion, '1.1.26120.1');
      expect(next.delta!.version, '1.465.80.0');
      expect(server.lastDeltaQuery.queryParameters['eng'], '1.1.26120.1');
    });

    test('גבול המרווח: 6 ימים לא, 7 כן', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.466.1.0';
      now = now.add(const Duration(days: 6));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      expect(server.downloads, 1);

      now = now.add(const Duration(days: 1));
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      expect(server.downloads, 2);
    });

    test('תשובה שאינה יומית אחרי הורדת חבילה חדשה — לא קפוא', () async {
      server.deltas[DefenderArch.x64] = '1.465.64.0';
      server.engine = '1.1.26110.6';
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      expect((await package()).deltaFrozen, isFalse);
    });

    test('ארכיטקטורה שבוטלה בהגדרות נמחקת מהכונן', () async {
      await mirror.sync(
        archs: {DefenderArch.x64, DefenderArch.arm64},
        refreshDays: 7,
        isCancelled: never,
      );
      expect(Directory(p.join(dir, 'files', 'arm64')).existsSync(), isTrue);

      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);

      expect(Directory(p.join(dir, 'files', 'arm64')).existsSync(), isFalse);
      expect(
        (await mirror.load())!.packages.keys,
        [DefenderArch.x64],
      );
    });

    test('ביטול באמצע: החבילה הישנה נשארת והחלקי נשמר', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      server.versions[DefenderArch.x64] = '1.466.1.0';
      now = now.add(const Duration(days: 8));

      final next = Completer<void>();
      var stop = false;
      final stopping = build(MockClient.streaming((request, _) async {
        final u = request.url;
        if (!u.path.endsWith('mpam-fe.exe')) {
          final r = await server.handle(http.Request('GET', u));
          return http.StreamedResponse(
            Stream.value(const <int>[]),
            r.statusCode,
            headers: r.headers,
          );
        }
        final body = StreamController<List<int>>();
        unawaited(() async {
          body.add(utf8.encode('ab'));
          await next.future;
          body.add(utf8.encode('cd'));
          await body.close();
        }());
        return http.StreamedResponse(
          body.stream,
          200,
          contentLength: 8,
          headers: {'etag': '"strong"', 'accept-ranges': 'bytes'},
        );
      }));
      addTearDown(stopping.dispose);

      final first = Completer<void>();
      final run = stopping.sync(
        archs: {DefenderArch.x64},
        refreshDays: 7,
        isCancelled: () => stop,
        onProgress: (_, received, __) {
          if (received >= 2 && !first.isCompleted) first.complete();
        },
      );
      final cancelled = expectLater(run, throwsA(isA<DefenderCancelled>()));
      await first.future;
      stop = true;
      next.complete();
      await cancelled;

      final package = (await mirror.load())!.packages[DefenderArch.x64]!;
      expect(package.version, '1.465.64.0');
      expect(File(package.pathIn(dir)!).existsSync(), isTrue);
      expect(
        File(p.join(dir, 'files', 'x64', '1.466.1.0', 'mpam-fe.exe.part'))
            .existsSync(),
        isTrue,
      );
    });

    test('הגודל בפועל מדווח בסוף הורדה בלי Content-Length', () async {
      final chunked = build(MockClient.streaming((request, _) async {
        final response = await server.handle(http.Request('GET', request.url));
        return http.StreamedResponse(
          Stream.value(response.bodyBytes),
          response.statusCode,
          headers: response.headers,
        );
      }));
      addTearDown(chunked.dispose);
      final sizes = <int>[];
      await chunked.sync(
        archs: {DefenderArch.x64},
        refreshDays: 7,
        isCancelled: never,
        onProgress: (_, received, total) {
          if (received == total && total > 0) sizes.add(total);
        },
      );
      final package = (await chunked.load())!.packages[DefenderArch.x64]!;
      expect(sizes, [package.sizeBytes, package.delta!.sizeBytes]);
    });

    test('כשל באחת הארכיטקטורות: השנייה נשמרת וה-checkedAt לא מתקדם', () async {
      server.failing.add(DefenderArch.arm64);

      await expectLater(
        mirror.sync(
          archs: {DefenderArch.x64, DefenderArch.arm64},
          refreshDays: 7,
          isCancelled: never,
        ),
        throwsA(isA<DefenderException>()),
      );

      final loaded = (await mirror.load())!;
      expect(loaded.packages.keys, [DefenderArch.x64]);
      expect(loaded.checkedAt, isNull);
    });

    test('כשל בעדכון היומי אחרי מלאה שהצליחה: המלאה נשמרת, checkedAt לא מתקדם',
        () async {
      server.failDeltaContent = true;

      await expectLater(
        mirror.sync(
          archs: {DefenderArch.x64},
          refreshDays: 7,
          isCancelled: never,
        ),
        throwsA(isA<DefenderException>()),
      );

      final loaded = (await mirror.load())!;
      final kept = loaded.packages[DefenderArch.x64]!;
      expect(kept.version, '1.465.64.0');
      expect(kept.delta, isNull);
      expect(loaded.checkedAt, isNull);
      expect(File(kept.pathIn(dir)!).existsSync(), isTrue);
    });

    test('כונן מלא — נזרק StorageFullException', () async {
      final full = build(MockClient.streaming((request, _) async {
        final u = request.url;
        if (!u.path.endsWith('mpam-fe.exe')) {
          final r = await server.handle(http.Request('GET', u));
          return http.StreamedResponse(
            Stream.value(const <int>[]),
            r.statusCode,
            headers: r.headers,
          );
        }
        final body = Stream<List<int>>.fromFuture(
          Future.error(
            FileSystemException(
              'write failed',
              'x',
              OSError('No space left on device', Platform.isWindows ? 112 : 28),
            ),
          ),
        );
        return http.StreamedResponse(body, 200, contentLength: 8);
      }));
      addTearDown(full.dispose);

      await expectLater(
        full.sync(
            archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never),
        throwsA(isA<StorageFullException>()),
      );
      expect(await full.load(), isNull);
    });
  });

  group('מטא-דאטה', () {
    Future<void> seed(String file, {int size = 5}) async {
      await Directory(dir).create(recursive: true);
      await File(p.join(dir, 'defender.json')).writeAsString(jsonEncode({
        'schemaVersion': 2,
        'checkedAt': now.toIso8601String(),
        'packages': {
          'x64': {
            'version': '1.465.64.0',
            'file': file,
            'sizeBytes': size,
            'sha256': 'ab',
            'downloadedAt': now.toIso8601String(),
          },
        },
      }));
    }

    test('נתיבים שבורחים מהתיקייה נדחים', () async {
      await File(p.join(temp.path, 'outside.exe')).writeAsString('12345');
      for (final bad in [
        '../../outside.exe',
        r'..\..\outside.exe',
        'files/../../../outside.exe',
        '/etc/passwd',
        r'C:\Windows\notepad.exe',
        r'\\server\share\x.exe',
      ]) {
        await seed(bad);
        final loaded = await mirror.load();
        expect(loaded?.packages, isEmpty, reason: bad);
      }
    });

    test('חבילה שהקובץ שלה חסר או בגודל אחר אינה נטענת', () async {
      await seed('files/x64/1.465.64.0/mpam-fe.exe');
      expect((await mirror.load())!.packages, isEmpty);

      final file = File(p.join(dir, 'files/x64/1.465.64.0/mpam-fe.exe'));
      await file.create(recursive: true);
      await file.writeAsString('1234');
      expect((await mirror.load())!.packages, isEmpty);

      await file.writeAsString('12345');
      expect((await mirror.load())!.packages.keys, [DefenderArch.x64]);
    });

    test('JSON פגום או גרסת סכמה לא מוכרת — null', () async {
      await Directory(dir).create(recursive: true);
      final meta = File(p.join(dir, 'defender.json'));
      await meta.writeAsString('{nope');
      expect(await mirror.load(), isNull);
      await meta.writeAsString('{"schemaVersion":3,"packages":{}}');
      expect(await mirror.load(), isNull);
    });

    test('סכמה 1 מתעלמים ממנה', () async {
      await Directory(dir).create(recursive: true);
      await File(p.join(dir, 'defender.json'))
          .writeAsString('{"schemaVersion":1,"packages":{}}');
      expect(await mirror.load(), isNull);
    });

    test('עדכון יומי שקובצו חסר נשמט והחבילה המלאה נשארת', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      final delta = (await mirror.load())!.packages[DefenderArch.x64]!.delta!;
      await File(delta.pathIn(dir)!).delete();

      final loaded = (await mirror.load())!.packages[DefenderArch.x64]!;
      expect(loaded.delta, isNull);
    });

    test('נתיב של עדכון יומי שבורח מהתיקייה נדחה', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      final meta = File(p.join(dir, 'defender.json'));
      final text = (await meta.readAsString()).replaceFirst(
        'files/x64/1.465.67.0/mpam-d.exe',
        '../../outside.exe',
      );
      await meta.writeAsString(text);

      final loaded = (await mirror.load())!.packages[DefenderArch.x64]!;
      expect(loaded.delta, isNull);
    });

    test('remove מוחק את כל התיקייה', () async {
      await mirror
          .sync(archs: {DefenderArch.x64}, refreshDays: 7, isCancelled: never);
      await mirror.remove();
      expect(Directory(dir).existsSync(), isFalse);
      expect(await mirror.load(), isNull);
    });
  });
}
