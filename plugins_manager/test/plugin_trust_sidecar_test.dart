import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';
import 'package:test/test.dart';

import 'support.dart';

// וקטור v2 הרשמי (trust-token-vector-v2.json): הארכיון הוא archiveUtf8
// עם ירידת שורה אמיתית בסוף.
const _archiveUtf8 = 'otzaria trust vector archive v2\n';
const _archiveSha256 =
    '232ab389e58342b612da22a14ff53f30bcc2c21da9bb7dd13f42c9174f222787';
const _version = '1.2.0';
const _token =
    'eyJ2IjoyLCJ1aWQiOiJjb20uZXhhbXBsZS52ZWN0b3IiLCJ2ZXJzaW9uIjoiMS4yLjAiLCJzaGEyNTYiOiIyMzJhYjM4OWU1ODM0MmI2MTJkYTIyYTE0ZmY1M2YzMGJjYzJjMjFkYTliYjdkZDEzZjQyYzkxNzRmMjIyNzg3IiwiaXNWZXJpZmllZCI6dHJ1ZSwiYWlUb3JhaENvbnRlbnQiOmZhbHNlLCJpYXQiOjE3NjU5MDAwMDB9.BhI_ZIgrkefdKTS66T1Xt2a5NwkXWuhV6-aHp1YX4ZqSy-0mRsc5C9UYaNsBfksDbiEUlNAG5_nERuGA2DdaAw';

void main() {
  late Directory temp;
  late String archive;
  late File sidecar;

  setUp(() {
    temp = createTempDir();
    archive = p.join(temp.path, 'plugin-$_version.otzplugin');
    File(archive).writeAsStringSync(_archiveUtf8);
    sidecar = File(PluginTrustSidecar.pathFor(archive));
  });
  tearDown(() => deleteTempDir(temp));

  String stale() {
    sidecar.writeAsStringSync('stale.token');
    return sidecar.path;
  }

  test('הווקטור עצמו: ה-sha256 של הארכיון והמטען מתאימים', () {
    expect(sha256Hex(utf8.encode(_archiveUtf8)), _archiveSha256);
    final payload = PluginTrustSidecar.decodePayload(_token)!;
    expect(payload['v'], 2);
    expect(payload['version'], _version);
    expect(payload['sha256'], _archiveSha256);
  });

  test('אסימון תואם: נכתב קובץ', () async {
    expect(await PluginTrustSidecar.sync(archive, _token, version: _version),
        isTrue);
    expect(sidecar.readAsStringSync(), _token);
    expect(await PluginTrustSidecar.sync(archive, _token, version: _version),
        isFalse);
  });

  test('אסימון תואם מחליף קובץ ישן אחר', () async {
    stale();
    await PluginTrustSidecar.sync(archive, _token, version: _version);
    expect(sidecar.readAsStringSync(), _token);
  });

  group('אסימון שאינו תואם: לא נכתב קובץ, וישן נמחק', () {
    Future<void> expectRejected(String? token,
        {String version = _version}) async {
      stale();
      await PluginTrustSidecar.sync(archive, token, version: version);
      expect(sidecar.existsSync(), isFalse);
      await PluginTrustSidecar.sync(archive, token, version: version);
      expect(sidecar.existsSync(), isFalse);
    }

    test('גרסה שונה', () => expectRejected(_token, version: '1.2.1'));

    test('sha256 שונה (תוכן הארכיון השתנה)', () async {
      File(archive).writeAsStringSync('${_archiveUtf8}x');
      await expectRejected(_token);
    });

    test('אסימון v1', () async {
      await expectRejected(
          fakeTrustToken(version: _version, sha256: _archiveSha256, v: 1));
    });

    test('זבל', () async {
      for (final garbage in [
        'garbage',
        'a.b',
        '!!!.???',
        'e30.sig',
        'bnVsbA.x'
      ]) {
        await expectRejected(garbage);
      }
    });

    test('אין אסימון', () => expectRejected(null));
  });

  test('אסימון לגרסה אחרת נדחה בלי לקרוא את הארכיון', () async {
    stale();
    File(archive).deleteSync();
    await PluginTrustSidecar.sync(archive, _token, version: '9.9.9');
    expect(sidecar.existsSync(), isFalse);
  });

  test('אסימון של גרסה אחרת לא מועתק לארכיון של גרסה ישנה', () async {
    final older = p.join(temp.path, 'plugin-1.1.0.otzplugin');
    File(older).writeAsStringSync('older archive');
    await PluginTrustSidecar.sync(older, _token, version: '1.1.0');
    expect(File(PluginTrustSidecar.pathFor(older)).existsSync(), isFalse);
  });

  group('copy', () {
    test('מועתק רק כשהאסימון תואם לתוכן ולגרסה', () async {
      final target = p.join(temp.path, 'copy.otzplugin');
      File(target).writeAsStringSync(_archiveUtf8);
      sidecar.writeAsStringSync(_token);
      await PluginTrustSidecar.copy(archive, target, version: _version);
      expect(
          File(PluginTrustSidecar.pathFor(target)).readAsStringSync(), _token);
    });

    test('תוכן או גרסה שונים: לא מועתק', () async {
      final target = p.join(temp.path, 'copy.otzplugin');
      sidecar.writeAsStringSync(_token);
      File(target).writeAsStringSync('other bytes');
      await PluginTrustSidecar.copy(archive, target);
      expect(File(PluginTrustSidecar.pathFor(target)).existsSync(), isFalse);

      File(target).writeAsStringSync(_archiveUtf8);
      await PluginTrustSidecar.copy(archive, target, version: '9.9.9');
      expect(File(PluginTrustSidecar.pathFor(target)).existsSync(), isFalse);
    });
  });
}
