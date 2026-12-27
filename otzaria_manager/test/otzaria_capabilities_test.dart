import 'dart:io';

import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sandbox.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('caps_'));
  tearDown(() => temp.deleteSync(recursive: true));

  void write(String text) =>
      File(p.join(temp.path, OtzariaCapabilities.fileName))
          .writeAsStringSync(text);

  test('אין קובץ או קובץ פגום — לא ידוע', () async {
    expect(await OtzariaCapabilities.read(temp.path), isNull);
    write('{not json');
    expect(await OtzariaCapabilities.read(temp.path), isNull);
    write('[1]');
    expect(await OtzariaCapabilities.read(temp.path), isNull);
  });

  test('השדות נקראים, גם אחרי BOM; מפתח חסר או מסוג אחר הוא לא ידוע', () async {
    write('\uFEFF{"formatVersion":1,"reportsQueueFormat":1,'
        '"pluginInstallResults":"1","appVersion":"0.9.98"}');

    final caps = await OtzariaCapabilities.read(temp.path);

    expect(caps?.reportsQueueFormat, 1);
    expect(caps?.pluginInstallResults, isNull);
  });

  test('C1 של exe אחר אינו קובע את הסכמה הקריאה', () {
    final exe = p.join(temp.path, 'otzaria.exe');
    int? resolve(String? exePath) =>
        OtzariaCapabilities.resolveReadableDbSchema(
          capabilities: OtzariaCapabilities(
            appVersion: '0.9.98',
            readableDbSchemaVersion: 6,
            exePath: exePath,
          ),
          launchPath: exe,
        );

    expect(resolve(exe), 6);
    expect(resolve(null), 6);
    expect(resolve(p.join(temp.path, 'other', 'otzaria.exe')), isNull);
  });

  test('מחרוזת ריקה וסכמה לא חיובית הן לא ידוע', () async {
    write('{"appVersion":"","exePath":"","readableDbSchemaVersion":0}');

    final caps = await OtzariaCapabilities.read(temp.path);

    expect(caps?.appVersion, isNull);
    expect(caps?.exePath, isNull);
    expect(caps?.readableDbSchemaVersion, isNull);
  });

  test('בבדיקות, קריאה משורש הנתונים האמיתי של אוצריא נכשלת', () async {
    sandboxRealDataRoot();
    final real =
        Platform.environment['APPDATA'] ?? Platform.environment['HOME'];
    final root = Platform.environment['APPDATA'] != null
        ? p.join(real!, 'otzaria')
        : p.join(real!, 'Library', 'Application Support', 'otzaria');

    await expectLater(
      OtzariaCapabilities.read(root),
      throwsA(isA<AssertionError>()),
    );
    expect(
        OtzariaManager.defaultEnvironment()['APPDATA'],
        isNot(
          Platform.environment['APPDATA'],
        ));
  });

  group('declaresSemanticFromMirror', () {
    const exe = '/opt/otzaria/otzaria';
    bool declares(
      Map<String, Object?> json, {
      String? installed = '0.9.98.3',
      String? launch = exe,
    }) =>
        OtzariaCapabilities.declaresSemanticFromMirror(
          capabilities: OtzariaCapabilities.fromJson({
            'exePath': exe,
            'appVersion': '0.9.98.3',
            'buildNumber': 99803,
            'semanticFromMirror': 1,
            ...json,
          }),
          launchPath: launch,
          installedVersion: installed,
        );

    test('the installed version answers, however its hotfix is written', () {
      expect(declares({}), isTrue);
      expect(declares({}, installed: '0.9.98+99803'), isTrue);
      expect(
        declares({}, installed: '0.9.98.3+812'),
        isTrue,
        reason: 'the build number of a release tag is another count',
      );
    });

    test('without the capability, or for another exe, nothing is declared', () {
      expect(declares({'semanticFromMirror': null}), isFalse);
      expect(declares({'semanticFromMirror': 0}), isFalse);
      expect(declares({'semanticFromMirror': '1'}), isFalse);
      expect(declares({'exePath': '/other/otzaria'}), isFalse);
      expect(declares({'exePath': null}), isFalse);
      expect(declares({}, launch: null), isFalse);
      expect(OtzariaCapabilities.declaresSemanticFromMirror(), isFalse);
    });

    test('a file of another version does not speak for the installed one', () {
      expect(declares({}, installed: '0.9.98.2'), isFalse);
      expect(declares({}, installed: '0.9.98+99802'), isFalse);
      expect(declares({}, installed: '0.9.99'), isFalse);
      expect(declares({}, installed: null), isFalse);
      expect(declares({'appVersion': null}), isFalse);
    });
  });
}
