import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'defender_models.dart';

typedef DefenderProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments,
);

sealed class DefenderScanOutcome {
  const DefenderScanOutcome();
}

class DefenderScanClean extends DefenderScanOutcome {
  const DefenderScanClean();
}

/// Defender מצא איום או נתקל בשגיאה בקובץ; [details] הן שורות הפלט האחרונות.
class DefenderScanThreats extends DefenderScanOutcome {
  const DefenderScanThreats(this.details);
  final String details;
}

class DefenderScanCancelled extends DefenderScanOutcome {
  const DefenderScanCancelled();
}

/// אין `MpCmdRun.exe` במחשב הזה (לא ווינדוס, או Defender הוסר).
class DefenderScanUnavailable extends DefenderScanOutcome {
  const DefenderScanUnavailable();
}

class DefenderScanFailed extends DefenderScanOutcome {
  const DefenderScanFailed(this.message);
  final String message;
}

/// סורק נתיב באמצעות `MpCmdRun.exe` — בלי הרמה, וניתן לביטול.
class DefenderScanner {
  DefenderScanner({
    DefenderProcessStarter? start,
    Map<String, String>? environment,
    this.detailLines = 20,
  })  : _start = start ?? Process.start,
        _environment = environment ?? Platform.environment;

  final DefenderProcessStarter _start;
  final Map<String, String> _environment;
  final int detailLines;

  Process? _process;
  bool _cancelled = false;

  /// הנתיב ל-`MpCmdRun.exe`: גרסת הפלטפורמה החדשה ביותר, ואחריה התיקייה
  /// הישנה, או `null`.
  Future<String?> locate() async {
    final programData = _environment['ProgramData'];
    if (programData != null) {
      final platform = Directory(
        p.join(programData, 'Microsoft', 'Windows Defender', 'Platform'),
      );
      if (await platform.exists()) {
        final versions = <String>[
          await for (final entry in platform.list())
            if (entry is Directory) p.basename(entry.path),
        ]..sort(compareDefenderVersions);
        for (final version in versions.reversed) {
          final candidate = p.join(platform.path, version, 'MpCmdRun.exe');
          if (await File(candidate).exists()) return candidate;
        }
      }
    }
    final programFiles = _environment['ProgramFiles'];
    if (programFiles != null) {
      final legacy = p.join(programFiles, 'Windows Defender', 'MpCmdRun.exe');
      if (await File(legacy).exists()) return legacy;
    }
    return null;
  }

  /// שורש הכונן של [path]; נתיב רשת (`\\server\share`) נסרק כמו שהוא.
  static String scanTargetFor(String path) {
    if (path.startsWith(r'\\')) return path;
    final drive = RegExp(r'^([A-Za-z]):').firstMatch(path);
    if (drive != null) return '${drive.group(1)}:\\';
    final root = p.rootPrefix(path);
    return root.isEmpty ? path : root;
  }

  Future<DefenderScanOutcome> scan(String target) async {
    final t = AppL10n.strings.defender;
    _cancelled = false;
    final executable = await locate();
    if (_cancelled) return const DefenderScanCancelled();
    if (executable == null) return const DefenderScanUnavailable();

    final Process process;
    try {
      process = await _start(
          executable, ['-Scan', '-ScanType', '3', '-File', target]);
    } on ProcessException catch (e) {
      return DefenderScanFailed(t.scanStartFailed(e.message));
    }
    _process = process;
    if (_cancelled) process.kill();

    final tail = <String>[];
    void collect(String line) {
      if (line.trim().isEmpty) return;
      tail.add(line.trimRight());
      if (tail.length > detailLines) tail.removeAt(0);
    }

    const decoder = Utf8Decoder(allowMalformed: true);
    final streams = [
      process.stdout
          .transform(decoder)
          .transform(const LineSplitter())
          .forEach(collect),
      process.stderr
          .transform(decoder)
          .transform(const LineSplitter())
          .forEach(collect),
    ];
    final int exitCode;
    try {
      exitCode = await process.exitCode;
      await Future.wait(streams);
    } finally {
      _process = null;
    }

    if (_cancelled) return const DefenderScanCancelled();
    final details = tail.join('\n');
    return switch (exitCode) {
      0 => const DefenderScanClean(),
      2 => DefenderScanThreats(details),
      _ => DefenderScanFailed(
          '${t.scanFailedExit(exitCode)}${details.isEmpty ? '' : '\n$details'}',
        ),
    };
  }

  void cancel() {
    _cancelled = true;
    _process?.kill();
  }
}
