import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/download_plan.dart';
import 'package:launcher_app/src/services/fat_drive_converter.dart';
import 'package:launcher_app/src/shell/download_failure.dart';
import 'package:launcher_app/src/shell/shell_tasks.dart';
import 'package:library_manager/library_manager.dart'
    show FileTooLargeForVolumeException;

void main() {
  DownloadFailure classify(
    String error, {
    Object? cause,
    bool fat = true,
    int? free,
  }) => classifyDownloadFailure(
    failed: const [MirrorComponent.library],
    errors: {MirrorComponent.library: error},
    causes: {MirrorComponent.library: cause},
    shabbat: false,
    isFatVolume: (_) => fat,
    freeBytesFor: (_) => free,
  );

  final fullError = FileSystemException(
    'write failed',
    r'E:\mirror\seforim.db.new',
    OSError('disk full', Platform.isWindows ? 112 : 28),
  );

  test('החריג המוגדר-סוג: כונן FAT, בלי תלות בנוסח ההודעה', () {
    final failure = classify(
      'x',
      cause: const FileTooLargeForVolumeException.at(r'E:\mirror', 'x'),
    );
    expect(failure.kind, DownloadFailureKind.fatVolume);
    expect(failure.dir, r'E:\mirror');
  });

  test('"הכונן מלא" בכונן FAT עם מקום פנוי: מגבלת פורמט', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      free: 8 << 30,
    );
    expect(failure.kind, DownloadFailureKind.fatVolume);
  });

  test('"הכונן מלא" בכונן FAT שבאמת התמלא: נשאר "אין מקום"', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      free: 1 << 20,
    );
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  test('"הכונן מלא" בכונן שאינו FAT: נשאר "אין מקום"', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      fat: false,
      free: 8 << 30,
    );
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  group('FatDriveConverter', () {
    FatDriveConverter converter({
      Future<int> Function(String, List<String>)? run,
      bool Function(String)? fat,
      bool windows = true,
    }) => FatDriveConverter(
      run: run,
      isFat: fat ?? (_) => true,
      isWindows: windows,
      systemDrive: 'C:',
      runningFrom: r'D:\app\launcher.exe',
      systemRoot: r'C:\Windows',
    );

    test('לא מציע את כונן המערכת, כונן התוכנה, נתיב רשת או לא-Windows', () {
      final c = converter();
      expect(c.convertibleDrive(r'C:\x'), isNull);
      expect(c.convertibleDrive(r'D:\x'), isNull);
      expect(c.convertibleDrive(r'\\server\share\x'), isNull);
      expect(c.convertibleDrive(r'E:\x'), 'E');
      expect(converter(windows: false).convertibleDrive(r'E:\x'), isNull);
    });

    test('התסריט קבוע, מאמת FAT, לא כופה ומשתמש בנתיב מלא', () {
      final script = FatDriveConverter.scriptFor('E');
      expect(script, contains('Get-Volume -DriveLetter E'));
      expect(script, contains("-notlike 'FAT*'"));
      expect(script, contains(r'C:\Windows\System32\convert.exe'));
      expect(script, contains('E: /fs:ntfs'));
      expect(script, contains(r'exit $LASTEXITCODE'));
      expect(script.toLowerCase(), isNot(contains('/x')));
    });

    test('הפקודה עוברת כ-EncodedCommand ובנתיב מלא', () async {
      late String exe;
      late List<String> args;
      final c = converter(
        run: (e, a) async {
          exe = e;
          args = a;
          return 1;
        },
      );
      await c.convert(r'E:\x');
      expect(exe, r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe');
      final bytes = base64.decode(args[args.indexOf('-EncodedCommand') + 1]);
      final decoded = String.fromCharCodes([
        for (var i = 0; i < bytes.length; i += 2) bytes[i] | bytes[i + 1] << 8,
      ]);
      expect(decoded, FatDriveConverter.scriptFor('E'));
    });

    test('הצלחה רק כשהקוד 0 והכונן כבר אינו FAT', () async {
      var fat = true;
      final c = converter(
        run: (a, b) async {
          fat = false;
          return 0;
        },
        fat: (_) => fat,
      );
      expect((await c.convert(r'E:\x')).outcome, FatConvertOutcome.converted);
    });

    test('קוד 0 בלי שינוי בכונן (דחייה לאתחול) נחשב כשל', () async {
      final c = converter(run: (a, b) async => 0);
      expect((await c.convert(r'E:\x')).outcome, FatConvertOutcome.failed);
    });

    test('כונן שכבר אינו FAT: לא מריץ דבר', () async {
      var ran = false;
      final c = converter(
        run: (a, b) async {
          ran = true;
          return 0;
        },
        fat: (_) => false,
      );
      expect((await c.convert(r'E:\x')).outcome, FatConvertOutcome.failed);
      expect(ran, isFalse);
    });

    test('חריג בהפעלה נחשב כשל ולא נזרק', () async {
      final c = converter(run: (a, b) async => throw StateError('boom'));
      expect((await c.convert(r'E:\x')).outcome, FatConvertOutcome.failed);
    });
  });
}
