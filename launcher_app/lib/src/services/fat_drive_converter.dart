import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart' show ElevatedProcess;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show DiskSpaceProbe;

enum FatConvertOutcome { converted, cancelled, failed }

class FatConvertResult {
  const FatConvertResult(this.outcome, {this.detail});

  final FatConvertOutcome outcome;
  final String? detail;
}

/// המרת כונן FAT ל-NTFS במקום (`convert`). Windows בלבד.
class FatDriveConverter {
  const FatDriveConverter({
    this.run,
    this.isFat,
    this.isWindows,
    this.systemDrive,
    this.runningFrom,
    this.systemRoot,
  });

  final Future<int> Function(String executable, List<String> arguments)? run;
  final bool Function(String dir)? isFat;
  final bool? isWindows;
  final String? systemDrive;
  final String? runningFrom;
  final String? systemRoot;

  static final _letter = RegExp(r'^([A-Za-z]):[\\/]');

  /// האות של הכונן שאפשר להמיר, או `null`: לא Windows, נתיב רשת, כונן המערכת,
  /// או הכונן שהלאנצ'ר רץ ממנו — ההמרה נועלת את הכונן והתוכנה נפגעת.
  String? convertibleDrive(String dir) {
    if (!(isWindows ?? Platform.isWindows)) return null;
    final letter = _letter.firstMatch(dir)?.group(1)?.toUpperCase();
    if (letter == null) return null;
    final system = (systemDrive ?? Platform.environment['SystemDrive'] ?? 'C:')
        .toUpperCase();
    if (system.startsWith(letter)) return null;
    final exe = runningFrom ?? Platform.resolvedExecutable;
    if (_letter.firstMatch(exe)?.group(1)?.toUpperCase() == letter) return null;
    return letter;
  }

  /// התסריט קבוע; רק [letter] (אות אחת, מ-regex) נכנסת אליו. התווית עוברת
  /// ל-stdin של `convert` בקידוד ה-OEM שלו, ושום דבר לא נכפה: כונן תפוס נכשל.
  static String scriptFor(String letter, {String root = r'C:\Windows'}) {
    final convert = '$root\\System32\\convert.exe';
    return "\$ErrorActionPreference='Stop'; "
        '\$v = Get-Volume -DriveLetter $letter; '
        "if (\$v.FileSystem -notlike 'FAT*') { exit 3 }; "
        '\$OutputEncoding = [Console]::OutputEncoding; '
        "\$v.FileSystemLabel | & '$convert' $letter: /fs:ntfs; "
        'exit \$LASTEXITCODE';
  }

  static String encodeCommand(String script) {
    final bytes = <int>[];
    for (final unit in script.codeUnits) {
      bytes
        ..add(unit & 0xFF)
        ..add(unit >> 8);
    }
    return base64.encode(bytes);
  }

  /// ההצלחה נקבעת לפי הכונן עצמו ולא לפי קוד היציאה: `convert` שדוחה
  /// להפעלה מחדש יוצא ב-0 והכונן נשאר FAT.
  Future<FatConvertResult> convert(String dir) async {
    final letter = convertibleDrive(dir);
    if (letter == null) {
      return const FatConvertResult(
        FatConvertOutcome.failed,
        detail: 'drive not convertible',
      );
    }
    final fat = isFat ?? DiskSpaceProbe.isKnownFat;
    if (!fat(dir)) {
      return const FatConvertResult(
        FatConvertOutcome.failed,
        detail: 'drive is no longer FAT',
      );
    }
    final root =
        systemRoot ?? Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final powershell =
        '$root\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
    final int code;
    try {
      code = await (run ?? _defaultRun)(powershell, [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        encodeCommand(scriptFor(letter, root: root)),
      ]);
    } catch (e) {
      return FatConvertResult(FatConvertOutcome.failed, detail: '$e');
    }
    if (code == ElevatedProcess.cancelledCode) {
      return const FatConvertResult(FatConvertOutcome.cancelled);
    }
    if (code == 0 && !fat(dir)) {
      return const FatConvertResult(FatConvertOutcome.converted);
    }
    return FatConvertResult(
      FatConvertOutcome.failed,
      detail: code == 0 ? 'scheduled or in use' : 'exit code $code',
    );
  }

  static Future<int> _defaultRun(
    String executable,
    List<String> arguments,
  ) async => (await ElevatedProcess.run(executable, arguments)).exitCode;
}
