import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';
import 'package:test/test.dart';

import 'support.dart';

const _tokenA = 'eyJ2IjoxfQ.c2lnbmF0dXJlLWE';

List<int> _archiveBytes(String id, String version) =>
    pluginBytes('{"id":"manifest-$id","version":"$version"}');

String _artifactToken(String id, String version, {bool isVerified = true}) =>
    fakeTrustToken(
      version: version,
      sha256: sha256Hex(_archiveBytes(id, version)),
      isVerified: isVerified,
    );

/// אתר מדומה: `/api/plugins` עם שדות האמון, וארכיון אמיתי לכל הורדה.
class _Site {
  _Site(this.plugins);

  List<Map<String, dynamic>> plugins;
  final List<String> downloads = [];

  http.Client build() => MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/plugins') return jsonResponse(plugins);
        if (path.endsWith('/download')) {
          downloads.add(path);
          final id = path.split('/')[3];
          final live = plugins.firstWhere((plugin) => plugin['id'] == id);
          return http.Response.bytes(
            _archiveBytes(id, '${live['version']}'),
            200,
          );
        }
        return http.Response('nope', 404);
      });
}

Map<String, dynamic> _remote({
  String id = 'a',
  String version = '1.0.0',
  Object? isVerified = true,
  Object? aiTorahContent = false,
  Object? trustToken = _tokenA,
}) =>
    {
      'id': id,
      'name': 'תוסף $id',
      'version': version,
      'status': 'stable',
      'downloadUrl': '/api/plugins/$id/download',
      if (isVerified != null) 'isVerified': isVerified,
      if (aiTorahContent != null) 'aiTorahContent': aiTorahContent,
      if (trustToken != null) 'trustToken': trustToken,
    };

void main() {
  sandboxRealDataRoot();
  late Directory temp;

  setUp(() => temp = createTempDir());
  tearDown(() => deleteTempDir(temp));

  group('StorePlugin — שדות האמון', () {
    StorePlugin parse(Map<String, dynamic> json) =>
        StorePlugin.fromApi(json, 'https://otzaria.test');

    test('בוליאני קפדני: רק true הוא true, וחסר הוא false', () {
      final strict = parse(_remote(isVerified: 'true', aiTorahContent: 1));
      expect(strict.isVerified, isFalse);
      expect(strict.aiTorahContent, isFalse);
      expect(strict.trustMarksKnown, isFalse);

      final missing = parse(_remote(isVerified: null, aiTorahContent: null));
      expect(missing.isVerified, isFalse);
      expect(missing.trustMarksKnown, isFalse);

      final known = parse(_remote(isVerified: false, aiTorahContent: true));
      expect(known.trustMarksKnown, isTrue);
      expect(known.aiTorahContent, isTrue);
    });

    test('אסימון: מחרוזת בצורת payload.signature עד 1024 תווים', () {
      expect(parse(_remote()).trustToken, _tokenA);
      expect(parse(_remote(trustToken: ' $_tokenA\n')).trustToken, _tokenA);
      expect(parse(_remote(trustToken: null)).trustToken, isNull);
      expect(parse(_remote(trustToken: 42)).trustToken, isNull);
      expect(parse(_remote(trustToken: 'no-dot')).trustToken, isNull);
      expect(parse(_remote(trustToken: 'a.b/../c')).trustToken, isNull);
      final long = 'a.${'b' * 1022}';
      expect(parse(_remote(trustToken: long)).trustToken, long);
      expect(parse(_remote(trustToken: '${long}b')).trustToken, isNull);
    });

    test('סימון: מאומת גובר, אדום רק לבינה מלאכותית שלא אומתה', () {
      expect(
        parse(_remote(isVerified: true, aiTorahContent: true)).trustMark,
        PluginTrustMark.verified,
      );
      expect(
        parse(_remote(isVerified: false, aiTorahContent: true)).trustMark,
        PluginTrustMark.aiTorahContent,
      );
      expect(
        parse(_remote(isVerified: false, aiTorahContent: false)).trustMark,
        PluginTrustMark.none,
      );
      expect(parse(_remote()).section, PluginStoreSection.verified);
      expect(
        parse(_remote(isVerified: false)).section,
        PluginStoreSection.independent,
      );
    });

    test('withTrustFrom מחליף רק את סימוני האמון', () {
      final old = parse(_remote(version: '1.0.0', trustToken: null))
          .copyWith(manifestId: 'm');
      final fresh = parse(
          _remote(version: '2.0.0', isVerified: false, aiTorahContent: true));
      final merged = old.withTrustFrom(fresh);
      expect(merged.version, '1.0.0');
      expect(merged.manifestId, 'm');
      expect(merged.trustMark, PluginTrustMark.aiTorahContent);
      expect(merged.trustToken, _tokenA);
    });

    test('קטלוג חדש נשמר ונקרא בלי לאבד דבר', () {
      final plugin = parse(_remote(isVerified: false, aiTorahContent: true));
      final catalog = PluginCatalog.fromJson(
        jsonDecode(jsonEncode(PluginCatalog(plugins: [plugin]).toJson()))
            as Map<String, dynamic>,
      );
      final restored = catalog.plugins.single;
      expect(restored, plugin);
      expect(restored.trustMarksKnown, isTrue);
      expect(restored.aiTorahContent, isTrue);
      expect(restored.trustToken, _tokenA);
      expect(hasTrustMarks(catalog.plugins), isTrue);
    });

    test('קטלוג ישן בלי השדות נטען, ונשמר בלי להמציא אותם', () {
      final catalog = PluginCatalog.fromJson({
        'plugins': [
          {'id': 'old', 'name': 'ישן', 'version': '1.0.0'},
        ],
      });
      final old = catalog.plugins.single;
      expect(old.isVerified, isFalse);
      expect(old.trustMarksKnown, isFalse);
      expect(old.trustToken, isNull);
      expect(hasTrustMarks(catalog.plugins), isFalse);
      expect(
        old.toJson().keys,
        isNot(anyOf(contains('isVerified'), contains('trustToken'))),
      );
    });
  });

  group('קובצי .otztrust במראה', () {
    PluginsManager manager(_Site site) => PluginsManager(
          resolveMirrorDir: () async => temp.path,
          resolvePluginsDir: () async =>
              p.join(temp.path, 'otzaria', 'plugins'),
          baseUrl: 'https://otzaria.test',
          httpClient: site.build(),
        );

    String archiveOf(String id, String version) =>
        p.join(temp.path, 'plugins', 'files', id, 'plugin-$version.otzplugin');

    String tokenOf(String version, [bool verified = true]) =>
        _artifactToken('a', version, isVerified: verified);

    File sidecarOf(String id, String version) =>
        File('${archiveOf(id, version)}.otztrust');

    test('נכתב ליד הארכיון, מתעדכן בלי הורדה, ונמחק כשאין אסימון', () async {
      final site = _Site([_remote(trustToken: tokenOf('1.0.0'))]);
      await manager(site).sync();
      expect(File(archiveOf('a', '1.0.0')).existsSync(), isTrue);
      expect(sidecarOf('a', '1.0.0').readAsStringSync(), tokenOf('1.0.0'));

      site.plugins = [
        _remote(isVerified: false, trustToken: tokenOf('1.0.0', false))
      ];
      final peek = await manager(site).peekOnlineUpdates();
      expect(peek.trustChangedPlugins, ['תוסף a']);
      expect(peek.updatedCount + peek.newCount + peek.missingCount, 0);
      expect(peek.hasUpdates, isTrue);
      await manager(site).sync();
      expect(site.downloads, hasLength(1));
      expect(
          sidecarOf('a', '1.0.0').readAsStringSync(), tokenOf('1.0.0', false));
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isFalse);

      site.plugins = [_remote(trustToken: null)];
      await manager(site).sync();
      expect(sidecarOf('a', '1.0.0').existsSync(), isFalse);
      expect(File(archiveOf('a', '1.0.0')).existsSync(), isTrue);
    });

    test('שרת ישן אינו מוחק קובץ אמון שכבר נמצא במראה', () async {
      final site = _Site([_remote(trustToken: tokenOf('1.0.0'))]);
      await manager(site).sync();
      site.plugins = [
        _remote(
          isVerified: null,
          aiTorahContent: null,
          trustToken: null,
        )
      ];
      await manager(site).sync();
      expect(sidecarOf('a', '1.0.0').readAsStringSync(), tokenOf('1.0.0'));
    });

    test('הגיזום משאיר את הקובץ של ארכיון שנשאר ומוחק עם ארכיון שנמחק',
        () async {
      final site = _Site([_remote(trustToken: tokenOf('1.0.0'))]);
      await manager(site).sync();
      final stray = File(p.join(
          temp.path, 'plugins', 'files', 'a', 'plugin-0.1.otzplugin.otztrust'))
        ..writeAsStringSync(tokenOf('1.0.0'));

      site.plugins = [_remote(version: '2.0.0', trustToken: tokenOf('2.0.0'))];
      await manager(site).sync();

      expect(stray.existsSync(), isFalse);
      expect(File(archiveOf('a', '1.0.0')).existsSync(), isFalse);
      expect(sidecarOf('a', '1.0.0').existsSync(), isFalse);
      expect(sidecarOf('a', '2.0.0').readAsStringSync(), tokenOf('2.0.0'));
    });

    test('שמירת עותק מצרפת את הקובץ ליד היעד', () async {
      final site = _Site([_remote(trustToken: tokenOf('1.0.0'))]);
      final m = manager(site);
      await m.sync();
      final plugin = (await m.load()).catalog.plugins.single;
      final dest = p.join(temp.path, 'out', 'copy.otzplugin');
      Directory(p.dirname(dest)).createSync();

      expect((await m.saveCopy(plugin, dest)).success, isTrue);
      expect(File('$dest.otztrust').readAsStringSync(), tokenOf('1.0.0'));
    });

    test('אסימון שאינו של הארכיון שנשמר לא נכתב בשום מסלול', () async {
      final foreign = _remote(trustToken: tokenOf('9.9.9'));
      final site = _Site([foreign]);
      final m = manager(site);
      await m.sync();
      expect(sidecarOf('a', '1.0.0').existsSync(), isFalse);

      final plugin = (await m.load()).catalog.plugins.single;
      final dest = p.join(temp.path, 'out', 'copy.otzplugin');
      Directory(p.dirname(dest)).createSync();
      expect((await m.saveCopy(plugin, dest)).success, isTrue);
      expect(File('$dest.otztrust').existsSync(), isFalse);
    });
  });

  group('מסירה לאוצריא', () {
    final xSha = sha256Hex(pluginBytes('{"id":"x"}'));
    final matching = fakeTrustToken(version: '1.0.0', sha256: xSha);
    final unverified =
        fakeTrustToken(version: '1.0.0', sha256: xSha, isVerified: false);

    test('הקובץ שליד הארכיון עובר לתיקיית המסירה', () async {
      final path = writePluginFile(temp, 'a.otzplugin', '{"id":"x"}');
      File('$path.otztrust').writeAsStringSync(matching);

      final delivered = await PluginDirectInstaller.deliverablePath(
        path,
        trustVersion: '1.0.0',
        accepts: (_) => true,
        handoffRoot: Directory(p.join(temp.path, 'handoff')),
      );
      expect(File('$delivered.otztrust').readAsStringSync(), matching);
    });

    test('קובץ אסימון שליד המקור שאינו של התוכן או של הגרסה לא מועתק',
        () async {
      final path = writePluginFile(temp, 'a.otzplugin', '{"id":"x"}');
      final handoff = Directory(p.join(temp.path, 'handoff'));
      final tokens = [
        fakeTrustToken(version: '1.0.0', sha256: 'f' * 64),
        fakeTrustToken(version: '1.0.0', sha256: xSha, v: 1),
        matching,
      ];
      final versions = ['1.0.0', '1.0.0', '2.0.0'];
      for (var i = 0; i < tokens.length; i++) {
        File('$path.otztrust').writeAsStringSync(tokens[i]);
        final delivered = await PluginDirectInstaller.deliverablePath(
          path,
          trustVersion: versions[i],
          accepts: (_) => true,
          handoffRoot: handoff,
        );
        expect(File('$delivered.otztrust').existsSync(), isFalse, reason: '$i');
      }
    });

    test('אסימון מהקטלוג גובר, ובלי שניהם אין קובץ', () async {
      final path = writePluginFile(temp, 'a.otzplugin', '{"id":"x"}');
      File('$path.otztrust').writeAsStringSync(matching);
      final handoff = Directory(p.join(temp.path, 'handoff'));

      final withToken = await PluginDirectInstaller.deliverablePath(
        path,
        trustToken: unverified,
        trustVersion: '1.0.0',
        accepts: (_) => true,
        handoffRoot: handoff,
      );
      expect(File('$withToken.otztrust').readAsStringSync(), unverified);

      File('$path.otztrust').deleteSync();
      final without = await PluginDirectInstaller.deliverablePath(
        path,
        accepts: (_) => true,
        handoffRoot: handoff,
      );
      expect(File('$without.otztrust').existsSync(), isFalse);
    });

    test('כשהקטלוג אומר שאין אסימון, קובץ ישן במראה אינו עובר', () async {
      final path = writePluginFile(temp, 'a.otzplugin', '{"id":"x"}');
      File('$path.otztrust').writeAsStringSync(matching);

      final delivered = await PluginDirectInstaller.deliverablePath(
        path,
        trustVersion: '1.0.0',
        trustFromCatalog: true,
        accepts: (_) => true,
        handoffRoot: Directory(p.join(temp.path, 'handoff')),
      );
      expect(File('$delivered.otztrust').existsSync(), isFalse);
    });
  });
}
