import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:test/test.dart';

void main() {
  final api = Uri.parse('https://api.github.com/repos/o/r/releases');
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('network-errors-test-');
  });
  tearDown(() => temp.delete(recursive: true));

  Future<FileDownloadResult> download(http.Client client) => downloadFile(
        client: client,
        url: 'https://example.test/app.exe',
        destinationPath: '${temp.path}/app.exe',
        maxAttempts: 1,
        statusError: (status) => StateError('HTTP $status'),
        sizeError: (actual, expected) => StateError('size $actual/$expected'),
      );

  test('418 מגיטהאב הוא חסימת סינון ולא "סטטוס 418"', () async {
    final client = MockClient((_) async => http.Response('', 418));

    await expectLater(
      githubGet(client, api, timeout: const Duration(seconds: 5)),
      throwsA(
        isA<NetworkBlockedException>()
            .having((e) => e.statusCode, 'statusCode', 418)
            .having(
              (e) => e.toString(),
              'message',
              AppL10n.strings.appDomain.networkBlockedByFilter(
                418,
                'api.github.com',
              ),
            ),
      ),
    );
  });

  test('עמוד HTML בסטטוס 200 מגיטהאב הוא חסימת סינון', () async {
    final client = MockClient(
      (request) async =>
          http.Response('<html>blocked</html>', 200, request: request),
    );

    await expectLater(
      githubGetJson(
        client,
        api,
        timeout: const Duration(seconds: 5),
        statusError: (status) => StateError('HTTP $status'),
      ),
      throwsA(
        isA<NetworkBlockedException>()
            .having((e) => e.uri.host, 'host', 'api.github.com'),
      ),
    );
  });

  test('HTML עם רווח ו-BOM מובילים, בלי request, הוא חסימה בסטטוס 200', () {
    final body = [
      0xEF, 0xBB, 0xBF, // BOM
      ...utf8.encode(' \n<!DOCTYPE html><html></html>'),
    ];

    expect(
      () => decodeGithubJson(http.Response.bytes(body, 200)),
      throwsA(
        isA<NetworkBlockedException>()
            .having((e) => e.uri.host, 'host', 'api.github.com')
            .having((e) => e.statusCode, 'statusCode', 200),
      ),
    );
  });

  test('גוף ריק ו-UTF-8 פגום נשארים FormatException', () {
    expect(
      () => decodeGithubJson(http.Response('', 200)),
      throwsFormatException,
    );
    expect(
      () => decodeGithubJson(
        http.Response.bytes(
            [...utf8.encode('{"name":"'), 0xff, 0x22, 0x7d], 200),
      ),
      throwsFormatException,
    );
  });

  test('JSON פגום שאינו HTML נשאר FormatException', () {
    expect(
      () => decodeGithubJson(http.Response('{oops', 200)),
      throwsFormatException,
    );
  });

  test('UTF-8 פגום שמתחיל בתג אינו הוכחה לחסימת סינון', () {
    expect(
      () => decodeGithubJson(
        http.Response.bytes([...utf8.encode('<html>'), 0xff], 200),
      ),
      throwsFormatException,
    );
  });

  test('כשל אישור TLS מקבל הודעה ייעודית', () async {
    final client = MockClient(
      (_) async => throw const HandshakeException('CERTIFICATE_VERIFY_FAILED'),
    );

    await expectLater(
      githubGet(client, api, timeout: const Duration(seconds: 5)),
      throwsA(
        isA<NetworkCertificateException>().having(
          (e) => e.toString(),
          'message',
          AppL10n.strings.appDomain
              .networkCertificateRejected('api.github.com'),
        ),
      ),
    );
  });

  test('הורדה: 418 היא חסימה, 403 (קישור חתום שפג) כללי, TLS כשל אישור',
      () async {
    await expectLater(
      download(MockClient((_) async => http.Response('', 418))),
      throwsA(isA<NetworkBlockedException>()),
    );
    await expectLater(
      download(MockClient((_) async => http.Response('', 403))),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      download(
        MockClient((_) async => throw const HandshakeException('bad cert')),
      ),
      throwsA(isA<NetworkCertificateException>()),
    );
    await expectLater(
      download(MockClient((_) async => http.Response('', 404))),
      throwsA(isA<StateError>()),
    );
  });

  test('trustCertificates מקבל את תעודות נטפרי פעמיים בלי לזרוק', () {
    final file = File('../launcher_app/assets/ca/netfree_root_ca_x2.pem');
    if (!file.existsSync()) {
      markTestSkipped('קובצי התעודות של הלאנצ׳ר אינם זמינים');
      return;
    }
    final bytes = file.readAsBytesSync();

    trustCertificates([bytes]);
    trustCertificates([bytes]);
  });
}
