import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

import '../services/app_logger.dart';
import '../services/failure_text.dart';
import 'defender_models.dart';
import 'defender_signature.dart';

typedef DefenderProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

typedef DefenderElevatedRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  bool rawLastArgument,
});

enum DefenderStepKind { full, delta }

/// מה ש-Defender במחשב הזה מדווח ברישום ובמנהל השירותים; כל שדה חסר הוא
/// `null`.
class DefenderMachineState {
  const DefenderMachineState({
    this.signatureVersion,
    this.baseVersion,
    this.engineVersion,
    this.appliedAt,
    this.serviceRunning,
  });

  final String? signatureVersion;
  final String? baseVersion;
  final String? engineVersion;

  /// מתי החתימות הותקנו לאחרונה (`AVSignatureApplied`).
  final DateTime? appliedAt;

  /// `false` — השירות `WinDefend` עצור או חסר, והתקנה לא תחול.
  final bool? serviceRunning;

  DefenderMachineState withService(bool? running) => DefenderMachineState(
        signatureVersion: signatureVersion,
        baseVersion: baseVersion,
        engineVersion: engineVersion,
        appliedAt: appliedAt,
        serviceRunning: running,
      );

  /// הבסיס הרשום, ובהיעדרו הבסיס שנגזר מגרסת החתימות.
  String? get effectiveBase =>
      baseVersion ??
      (signatureVersion == null ? null : defenderBaseOf(signatureVersion!));
}

/// שלב אחד בעדכון: קובץ אחד מהכונן, עם מה שצריך כדי לאמת אותו.
class DefenderPlanStep {
  const DefenderPlanStep({
    required this.kind,
    required this.version,
    required this.sizeBytes,
    required this.sha256,
    required this.sourcePath,
  });

  final DefenderStepKind kind;
  final String version;
  final int sizeBytes;
  final String sha256;
  final String sourcePath;

  String get fileName =>
      kind == DefenderStepKind.full ? 'mpam-fe.exe' : 'mpam-d.exe';
}

/// הצעדים שהמחשב הזה צריך, מחושבים מקומית לפני כל הרצה.
class DefenderApplyPlan {
  const DefenderApplyPlan({
    required this.steps,
    required this.package,
    this.machine,
    this.fallback,
  });

  final List<DefenderPlanStep> steps;
  final DefenderPackage package;
  final DefenderMachineState? machine;

  /// מלאה ויומי, אם היומי לבדו לא חל; רק כשהמלאה חדשה ממה שמותקן.
  final List<DefenderPlanStep>? fallback;

  bool get isCurrent => steps.isEmpty;
  bool get needsFull => steps.any((s) => s.kind == DefenderStepKind.full);
  bool get hasDelta => steps.any((s) => s.kind == DefenderStepKind.delta);

  static DefenderApplyPlan build({
    required DefenderPackage package,
    required DefenderMachineState? machine,
    required String defenderDir,
  }) {
    final delta = package.delta;
    final best = package.newestVersion;
    final installed = machine?.signatureVersion;
    final engine = machine?.engineVersion;
    final engineWanted = package.engineVersion;
    final needsEngine = engineWanted != null &&
        (engine == null || compareDefenderVersions(engine, engineWanted) < 0);
    if (installed != null &&
        (compareDefenderVersions(installed, best) > 0 ||
            (compareDefenderVersions(installed, best) == 0 && !needsEngine))) {
      return DefenderApplyPlan(
        steps: const [],
        package: package,
        machine: machine,
      );
    }
    final fullPath = package.pathIn(defenderDir);
    final fullStep = fullPath == null
        ? null
        : DefenderPlanStep(
            kind: DefenderStepKind.full,
            version: package.version,
            sizeBytes: package.sizeBytes,
            sha256: package.sha256,
            sourcePath: fullPath,
          );
    final deltaPath = delta?.pathIn(defenderDir);
    final deltaStep = delta == null || deltaPath == null
        ? null
        : DefenderPlanStep(
            kind: DefenderStepKind.delta,
            version: delta.version,
            sizeBytes: delta.sizeBytes,
            sha256: delta.sha256,
            sourcePath: deltaPath,
          );
    final base = machine?.effectiveBase;
    final needsFull = installed == null ||
        base == null ||
        compareDefenderVersions(base, package.baseVersion) < 0 ||
        needsEngine;
    // עדכון יומי לבדו לא יחול על מחשב שצריך את החבילה המלאה.
    final steps = needsFull && fullStep == null
        ? const <DefenderPlanStep>[]
        : needsFull || deltaStep == null
            ? [
                if (fullStep != null) fullStep,
                if (deltaStep != null) deltaStep,
              ]
            : [deltaStep];
    final fallback = !needsFull &&
            deltaStep != null &&
            fullStep != null &&
            compareDefenderVersions(package.version, installed) > 0
        ? [fullStep, deltaStep]
        : null;
    return DefenderApplyPlan(
      steps: steps,
      package: package,
      machine: machine,
      fallback: fallback,
    );
  }
}

class DefenderStepResult {
  const DefenderStepResult(this.step, {required this.applied});
  final DefenderPlanStep step;
  final bool applied;
}

sealed class DefenderApplyOutcome {
  const DefenderApplyOutcome();
}

/// כל השלבים חלו; החתימות במחשב הן עכשיו מהגרסה [version] (או חדשה ממנה).
class DefenderUpdated extends DefenderApplyOutcome {
  const DefenderUpdated(this.version, this.results);
  final String version;
  final List<DefenderStepResult> results;
}

class DefenderAlreadyCurrent extends DefenderApplyOutcome {
  const DefenderAlreadyCurrent(this.installedVersion);
  final String installedVersion;
}

/// המשתמש סירב בחלון ה-UAC.
class DefenderDeclined extends DefenderApplyOutcome {
  const DefenderDeclined();
}

/// הסכום הבודק של קובץ שבכונן אינו תואם — שום שלב לא הורץ.
class DefenderDamaged extends DefenderApplyOutcome {
  const DefenderDamaged(this.message);
  final String message;
}

/// הבדיקה של Authenticode נכשלה — שום שלב לא הורץ. [message] מפרט למה.
class DefenderSignatureInvalid extends DefenderApplyOutcome {
  const DefenderSignatureInvalid(this.message, {this.inconclusive = false});
  final String message;

  /// ראו [DefenderCheck.inconclusive].
  final bool inconclusive;
}

/// ההרצה לא הצליחה במלואה; [results] אומרות אילו שלבים חלו בפועל.
class DefenderApplyFailed extends DefenderApplyOutcome {
  const DefenderApplyFailed(
    this.message, {
    this.exitCode,
    this.results = const [],
  });
  final String message;
  final int? exitCode;
  final List<DefenderStepResult> results;
}

/// תוצאת ניסיון להפעיל את שירות Defender.
sealed class DefenderServiceOutcome {
  const DefenderServiceOutcome();
}

class DefenderServiceStarted extends DefenderServiceOutcome {
  const DefenderServiceStarted();
}

class DefenderServiceDeclined extends DefenderServiceOutcome {
  const DefenderServiceDeclined();
}

/// [exitCode] של `sc start`, כשהוא הגיע לרוץ.
class DefenderServiceFailed extends DefenderServiceOutcome {
  const DefenderServiceFailed([this.exitCode]);
  final int? exitCode;
}

/// מתקין את החבילות שבכונן ב-Defender של המחשב הזה (ווינדוס בלבד).
class DefenderInstaller {
  DefenderInstaller({
    DefenderProcessRunner? runProcess,
    DefenderElevatedRunner? runElevated,
    DefenderVerifier? verifier,
    Directory? tempRoot,
    Map<String, String>? environment,
    this.settleAttempts = 20,
    this.fullSettleAttempts = 120,
    this.settleDelay = const Duration(milliseconds: 500),
  })  : _runProcess = runProcess ?? _defaultRunProcess,
        _runElevated = runElevated ?? _defaultRunElevated,
        _verifier = verifier ?? DefenderVerifier(),
        _tempRoot = tempRoot ?? Directory.systemTemp,
        _environment = environment;

  final DefenderProcessRunner _runProcess;
  final DefenderElevatedRunner _runElevated;
  final DefenderVerifier _verifier;
  final Directory _tempRoot;
  final Map<String, String>? _environment;

  /// הרישום מתעדכן לפעמים רגע אחרי שהמתקין יוצא; עד כמה פעמים לקרוא שוב.
  final int settleAttempts;

  /// כנ"ל אחרי חבילה מלאה: טעינת בסיס ומנוע חדשים אורכת הרבה יותר.
  final int fullSettleAttempts;
  final Duration settleDelay;

  /// מצבי `WinDefend` (`STOPPED`, `RUNNING`) ו-`ERROR_SERVICE_DOES_NOT_EXIST`.
  static const int _serviceStoppedState = 1;
  static const int _serviceRunningState = 4;
  static const int _serviceMissing = 1060;

  /// `ERROR_SERVICE_ALREADY_RUNNING`: גם הוא תשובה שהשירות פועל.
  static const int _serviceAlreadyRunning = 1056;

  /// `GetSystemDirectory` ולא משתנה סביבה, שתוכנה אחרת יכולה להסיט.
  late final String _system32 = _environment != null
      ? p.windows.join(_environment['SystemRoot'] ?? r'C:\Windows', 'System32')
      : _nativeSystemDirectory() ?? r'C:\Windows\System32';

  String get _regExe => p.windows.join(_system32, 'reg.exe');

  String get _scExe => p.windows.join(_system32, 'sc.exe');

  String get _cmdExe => p.windows.join(_system32, 'cmd.exe');

  static String? _nativeSystemDirectory() {
    if (!Platform.isWindows) return null;
    return using((arena) {
      final buffer = arena<Uint16>(MAX_PATH + 1).cast<Utf16>();
      final length = GetSystemDirectory(buffer, MAX_PATH + 1);
      return length == 0 || length > MAX_PATH ? null : buffer.toDartString();
    });
  }

  static Future<ProcessResult> _defaultRunProcess(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) =>
      Process.run(executable, arguments, environment: environment);

  static Future<ProcessResult> _defaultRunElevated(
    String executable,
    List<String> arguments, {
    bool rawLastArgument = false,
  }) =>
      ElevatedProcess.run(
        executable,
        arguments,
        rawLastArgument: rawLastArgument,
        hidden: true,
      );

  /// מצב החתימות ב-Defender, או `null` כשאי אפשר לקרוא את הרישום.
  Future<DefenderMachineState?> machineState() async {
    final ProcessResult result;
    try {
      result = await _runProcess(_regExe, const [
        'query',
        r'HKLM\SOFTWARE\Microsoft\Windows Defender\Signature Updates',
      ]);
    } on ProcessException {
      return null;
    }
    if (result.exitCode != 0) return null;
    return parseRegState('${result.stdout}').withService(
      await _serviceRunning(),
    );
  }

  Future<bool?> _serviceRunning() async {
    try {
      final result = await _runProcess(_scExe, const ['query', 'WinDefend']);
      if (result.exitCode == _serviceMissing) return false;
      if (result.exitCode != 0) return null;
      return parseServiceRunning('${result.stdout}');
    } on ProcessException {
      return null;
    }
  }

  /// `STATE : 4  RUNNING`; המספר אינו מתורגם בגרסאות שפה של Windows.
  /// מצבי ביניים (מתחיל, נעצר) אינם "כבוי" — `null`.
  static bool? parseServiceRunning(String output) {
    final match =
        RegExp(r'^\s*STATE\s*:\s*(\d+)', multiLine: true).firstMatch(output);
    return switch (int.tryParse(match?.group(1) ?? '')) {
      _serviceRunningState => true,
      _serviceStoppedState => false,
      _ => null,
    };
  }

  static DefenderMachineState parseRegState(String output) {
    String? value(String name) {
      final match = RegExp(
        '^\\s*$name\\s+REG_SZ\\s+(\\S+)',
        caseSensitive: false,
        multiLine: true,
      ).firstMatch(output);
      final text = match?.group(1);
      return isDefenderVersion(text) ? text : null;
    }

    return DefenderMachineState(
      signatureVersion: value('AVSignatureVersion'),
      baseVersion: value('AVSignatureBaseVersion'),
      engineVersion: value('EngineVersion'),
      appliedAt: parseFileTime(output, 'AVSignatureApplied'),
    );
  }

  /// ערך `REG_BINARY` של `FILETIME` (8 בתים, little-endian), או `null`.
  static DateTime? parseFileTime(String output, String name) {
    final match = RegExp(
      '^\\s*$name\\s+REG_BINARY\\s+([0-9A-Fa-f]{16})\\s*\$',
      caseSensitive: false,
      multiLine: true,
    ).firstMatch(output);
    final hex = match?.group(1);
    if (hex == null) return null;
    var ticks = 0;
    for (var i = 7; i >= 0; i--) {
      ticks =
          (ticks << 8) | int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return defenderFileTime(ticks);
  }

  /// מאמת את כל קבצי [plan] ורק אז מריץ אותם, בחלון הרשאה אחד כשאפשר.
  /// כשהיומי לבדו לא חל, מנסה פעם אחת את [DefenderApplyPlan.fallback].
  /// [onFallback] — התוכנית שרצה מעכשיו במקום [plan].
  Future<DefenderApplyOutcome> apply(
    DefenderApplyPlan plan, {
    void Function(DefenderApplyPlan plan)? onFallback,
  }) async {
    if (plan.isCurrent) {
      return DefenderAlreadyCurrent(plan.machine?.signatureVersion ?? '');
    }

    final temp = await _tempRoot.createTemp('otzaria-defender-');
    try {
      final outcome = await _attempt(plan, plan.steps, temp);
      final fallback = plan.fallback;
      if (fallback == null ||
          outcome is! DefenderApplyFailed ||
          outcome.results.isEmpty) {
        return outcome;
      }
      onFallback?.call(
        DefenderApplyPlan(
          steps: fallback,
          package: plan.package,
          machine: plan.machine,
        ),
      );
      final retry = await _attempt(plan, fallback, temp);
      return retry is DefenderDeclined ? outcome : retry;
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // נעול רגע (אנטי-וירוס); תיקייה זמנית ריקה מחשיבות.
      }
    }
  }

  Future<DefenderApplyOutcome> _attempt(
    DefenderApplyPlan plan,
    List<DefenderPlanStep> steps,
    Directory temp,
  ) async {
    final locks = <_ReadLock>[];
    try {
      return await _runVerified(plan, steps, temp, locks);
    } finally {
      for (final lock in locks) {
        lock.release();
      }
    }
  }

  Future<DefenderApplyOutcome> _runVerified(
    DefenderApplyPlan plan,
    List<DefenderPlanStep> steps,
    Directory temp,
    List<_ReadLock> locks,
  ) async {
    final t = AppL10n.strings.defender;
    final dir = await temp.createTemp('run');
    final copies = <String>[];
    for (final step in steps) {
      final copy = p.join(dir.path, step.fileName);
      try {
        await File(step.sourcePath).copy(copy);
        // לפני הבדיקה ועד סוף ההרצה: מה שנבדק הוא מה שירוץ כמנהל.
        locks.add(_ReadLock.acquire(copy));
      } on FileSystemException catch (e) {
        return DefenderApplyFailed(t.copyFailed(describeFailure(e)));
      }
      final String digest;
      try {
        digest = await defenderSha256Of(copy);
      } on FileSystemException catch (e) {
        return DefenderApplyFailed(t.copyFailed(describeFailure(e)));
      }
      if (digest != step.sha256.toLowerCase()) {
        AppLogger.maybeInstance?.warn(
          'קובץ Defender פגום: ${step.fileName} sha256=$digest '
          'expected=${step.sha256}',
        );
        return DefenderDamaged(t.fileDamaged);
      }
      final check = await _verifier.check(
        copy,
        fileName: step.fileName,
        version: step.version,
      );
      if (check.failure case final failure?) {
        return DefenderSignatureInvalid(
          failure,
          inconclusive: check.inconclusive,
        );
      }
      copies.add(copy);
    }

    var lastExit = 0;
    var ranAny = false;
    var laterCancelled = false;
    try {
      if (copies.length > 1 && copies.every(_cmdSafe)) {
        // `start /wait`: `cmd /c` alone does not wait for a GUI program.
        final run = await _runElevated(
          _cmdExe,
          [
            '/d',
            '/s',
            '/c',
            '"${copies.map((c) => 'start "" /wait "$c" $quietArgument').join(' & ')}"',
          ],
          rawLastArgument: true,
        );
        if (run.exitCode == ElevatedProcess.cancelledCode) {
          return const DefenderDeclined();
        }
        lastExit = run.exitCode;
        ranAny = true;
      } else {
        for (final copy in copies) {
          final run = await _runElevated(
            copy,
            const [quietArgument],
            rawLastArgument: false,
          );
          if (run.exitCode == ElevatedProcess.cancelledCode) {
            if (!ranAny) return const DefenderDeclined();
            lastExit = run.exitCode;
            laterCancelled = true;
            break;
          }
          lastExit = run.exitCode;
          ranAny = true;
        }
      }
    } catch (e) {
      if (!ranAny) {
        return DefenderApplyFailed(t.runFailed(describeFailure(e)));
      }
    }

    List<DefenderStepResult> resultsFor(DefenderMachineState? state) => [
          for (final step in steps)
            DefenderStepResult(
              step,
              applied: _applied(step, plan.package, state),
            ),
        ];
    var after = await machineState();
    var results = resultsFor(after);
    final settle = lastExit == 0 && !laterCancelled;
    final attempts = steps.any((s) => s.kind == DefenderStepKind.full)
        ? fullSettleAttempts
        : settleAttempts;
    for (var i = 0;
        settle && i < attempts && !results.every((r) => r.applied);
        i++) {
      await Future<void>.delayed(settleDelay);
      after = await machineState();
      results = resultsFor(after);
    }
    if (results.every((r) => r.applied) && after?.signatureVersion != null) {
      return DefenderUpdated(after!.signatureVersion!, results);
    }
    return DefenderApplyFailed(
      laterCancelled ? t.laterStepCancelled : t.versionNotUpdated(lastExit),
      exitCode: lastExit,
      results: results,
    );
  }

  /// מפעיל את `WinDefend` אחרי חלון הרשאה, ומחכה שירוץ.
  Future<DefenderServiceOutcome> startService() async {
    final ProcessResult run;
    try {
      run = await _runElevated(
        _scExe,
        const ['start', 'WinDefend'],
        rawLastArgument: false,
      );
    } catch (_) {
      return const DefenderServiceFailed();
    }
    if (run.exitCode == ElevatedProcess.cancelledCode) {
      return const DefenderServiceDeclined();
    }
    if (run.exitCode != 0 && run.exitCode != _serviceAlreadyRunning) {
      return DefenderServiceFailed(run.exitCode);
    }
    for (var i = 0; i <= settleAttempts; i++) {
      if (await _serviceRunning() == true) {
        return const DefenderServiceStarted();
      }
      if (i < settleAttempts) await Future<void>.delayed(settleDelay);
    }
    return const DefenderServiceFailed();
  }

  /// מתקין חבילת חתימות בלי חלון התקדמות.
  static const String quietArgument = '-q';

  static final RegExp _cmdMeta = RegExp(r'[&|<>^%"!]');

  static bool _cmdSafe(String path) => !_cmdMeta.hasMatch(path);

  static bool _applied(
    DefenderPlanStep step,
    DefenderPackage package,
    DefenderMachineState? after,
  ) {
    if (after == null) return false;
    switch (step.kind) {
      case DefenderStepKind.delta:
        final v = after.signatureVersion;
        return v != null && compareDefenderVersions(v, step.version) >= 0;
      case DefenderStepKind.full:
        final v = after.signatureVersion;
        if (v == null || compareDefenderVersions(v, step.version) < 0) {
          return false;
        }
        final base = after.effectiveBase;
        if (base == null ||
            compareDefenderVersions(base, package.baseVersion) < 0) {
          return false;
        }
        final wanted = package.engineVersion;
        final engine = after.engineVersion;
        return wanted == null ||
            (engine != null && compareDefenderVersions(engine, wanted) >= 0);
    }
  }
}

/// ידית קריאה שמונעת מכל תהליך אחר לשנות, למחוק או להחליף את הקובץ.
class _ReadLock {
  _ReadLock._(this._handle);

  final int? _handle;

  static _ReadLock acquire(String path) {
    if (!Platform.isWindows) return _ReadLock._(null);
    return using((arena) {
      final handle = CreateFile(
        path.toNativeUtf16(allocator: arena),
        GENERIC_READ,
        FILE_SHARE_READ,
        nullptr,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL,
      );
      if (handle == INVALID_HANDLE_VALUE) {
        throw FileSystemException(
          'CreateFile',
          path,
          OSError('', GetLastError()),
        );
      }
      return _ReadLock._(handle);
    });
  }

  void release() {
    if (_handle case final handle?) CloseHandle(handle);
  }
}
