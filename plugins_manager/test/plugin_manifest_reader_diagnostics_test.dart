import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/src/services/plugin_manifest_reader.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('manifest_diag'));
  tearDown(() => temp.deleteSync(recursive: true));

  List<int> zipWithManifest(String json) {
    final archive = Archive()
      ..addFile(
        ArchiveFile('manifest.json', json.length, utf8.encode(json)),
      );
    return ZipEncoder().encode(archive);
  }

  test('manifest דחוס גדול נדחה לפני קריאת התוכן לזיכרון', () {
    final stream = _OversizedManifestStream();
    final manifest = ArchiveFile.stream('manifest.json', stream)..size = 100;
    expect(PluginManifestReader.boundedBytes(manifest, 1 << 20), isNull);
    expect(stream.materialized, isFalse);
  });

  test('קובץ תקין נקרא בלי כשל', () {
    final path = p.join(temp.path, 'ok.otzplugin');
    File(path).writeAsBytesSync(zipWithManifest('{"id":"x","version":"1"}'));
    final read = PluginManifestReader.readDetailed(path);
    expect(read.failure, isNull);
    expect(read.manifest?['id'], 'x');
  });

  test('קובץ שאינו ZIP מדווח כשל ואבחון עם גודל וראש', () {
    final path = p.join(temp.path, 'bad.otzplugin');
    File(path).writeAsStringSync('<html>maintenance</html>');
    final read = PluginManifestReader.readDetailed(path);
    expect(read.manifest, isNull);
    expect(read.failure, startsWith('notZip'));
    final detail = PluginManifestReader.describeFile(path, read.failure);
    expect(detail, contains('size=24'));
    expect(detail, contains('head=3c68746d6c3e6d61'));
  });

  test('ZIP בלי manifest מדווח noManifest', () {
    final path = p.join(temp.path, 'nomanifest.otzplugin');
    final archive = Archive()..addFile(ArchiveFile('a.txt', 1, [65]));
    File(path).writeAsBytesSync(ZipEncoder().encode(archive));
    expect(PluginManifestReader.readDetailed(path).failure, 'noManifest');
  });

  test('קובץ חסר: שגיאת io ואבחון בלי זריקה', () {
    final path = p.join(temp.path, 'missing.otzplugin');
    final read = PluginManifestReader.readDetailed(path);
    expect(read.manifest, isNull);
    expect(read.failure, isNotNull);
    expect(PluginManifestReader.describeFile(path, read.failure),
        contains('reason='));
  });

  test('ניסיון חוזר מצליח כשהקובץ מוכן אחרי השהיה קצרה', () async {
    final path = p.join(temp.path, 'late.otzplugin');
    final read = await PluginManifestReader.readWithRetry(
      path,
      delay: const Duration(milliseconds: 50),
      checkCancelled: () {
        if (!File(path).existsSync()) {
          File(path).writeAsBytesSync(zipWithManifest('{"id":"late"}'));
        }
      },
    );
    expect(read.manifest?['id'], 'late');
  });

  test('קובץ ריק שנעשה קריא בזמן ההשהיה נקרא שוב', () async {
    final path = p.join(temp.path, 'empty-late.otzplugin');
    File(path).writeAsBytesSync([]);
    final read = await PluginManifestReader.readWithRetry(
      path,
      delay: const Duration(milliseconds: 5),
      checkCancelled: () {
        File(path).writeAsBytesSync(zipWithManifest('{"id":"ready"}'));
      },
    );
    expect(read.manifest?['id'], 'ready');
  });

  test('ביטול שנשלח בזמן ההשהיה עוצר את הניסיון הבא', () async {
    final path = p.join(temp.path, 'cancel-during-wait.otzplugin');
    var cancelled = false;
    final timer =
        Timer(const Duration(milliseconds: 10), () => cancelled = true);
    try {
      await expectLater(
        PluginManifestReader.readWithRetry(
          path,
          delay: const Duration(milliseconds: 50),
          checkCancelled: () {
            if (cancelled) throw StateError('cancelled');
          },
        ),
        throwsStateError,
      );
    } finally {
      timer.cancel();
    }
  });

  test('כשל דטרמיניסטי אינו מנסה שוב', () async {
    final path = p.join(temp.path, 'nomanifest2.otzplugin');
    final archive = Archive()..addFile(ArchiveFile('a.txt', 1, [65]));
    File(path).writeAsBytesSync(ZipEncoder().encode(archive));
    var calls = 0;
    final read = await PluginManifestReader.readWithRetry(
      path,
      delay: const Duration(milliseconds: 5),
      checkCancelled: () => calls++,
    );
    expect(read.failure, 'noManifest');
    expect(calls, 0);
  });

  test('ביטול באמצע הניסיון החוזר עוצר את הקריאה', () async {
    final path = p.join(temp.path, 'cancel.otzplugin');
    await expectLater(
      PluginManifestReader.readWithRetry(
        path,
        delay: const Duration(milliseconds: 5),
        checkCancelled: () => throw StateError('cancelled'),
      ),
      throwsStateError,
    );
  });

  test('ניסיון חוזר מוותר אחרי מספר הניסיונות', () async {
    final path = p.join(temp.path, 'never.otzplugin');
    final read = await PluginManifestReader.readWithRetry(
      path,
      attempts: 2,
      delay: const Duration(milliseconds: 10),
    );
    expect(read.manifest, isNull);
  });
}

class _OversizedManifestStream extends InputMemoryStream {
  _OversizedManifestStream() : super(Uint8List(0));

  bool materialized = false;

  @override
  int get length => 2 << 20;

  @override
  Uint8List toUint8List() {
    materialized = true;
    return Uint8List(length);
  }
}
