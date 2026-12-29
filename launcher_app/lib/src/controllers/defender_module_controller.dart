import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart'
    show OtzariaArch, WindowsArch;
import 'package:path/path.dart' as p;

import '../defender/defender_installer.dart';
import '../defender/defender_mirror.dart';
import '../defender/defender_models.dart';
import '../defender/defender_scanner.dart';
import '../services/app_logger.dart';
import '../services/failure_text.dart';
import '../services/storage_failure.dart';
import '../settings/app_settings.dart';
import 'dispose_guard.dart';
import 'progress_notifier.dart';

/// מחיקת החבילות נדחתה: הורדה או עדכון משתמשים בהן עכשיו.
class DefenderDriveBusy implements Exception {
  const DefenderDriveBusy();
}

/// חתימות Defender דרך הכונן: הורדה במחשב המקוון, ועדכון וסריקה במנותק.
/// ההורדה כבויה כברירת מחדל ונשלטת מ-[AppSettings.defenderUpdates].
class DefenderModuleController extends ChangeNotifier
    with DisposeGuard, SilentAfterDispose, ProgressNotifier {
  DefenderModuleController({
    required String mirrorRootDir,
    DefenderMirror? mirror,
    DefenderInstaller? installer,
    DefenderScanner? scanner,
    bool? isWindows,
    OtzariaArch Function()? machineArch,
  })  : _mirror = mirror ??
            DefenderMirror(defenderDir: p.join(mirrorRootDir, 'defender')),
        _installer = installer ?? DefenderInstaller(),
        _scanner = scanner ?? DefenderScanner(),
        _isWindows = isWindows ?? Platform.isWindows,
        _machineArch = machineArch ?? WindowsArch.machine;

  final DefenderMirror _mirror;
  final DefenderInstaller _installer;
  final DefenderScanner _scanner;
  final bool _isWindows;
  final OtzariaArch Function() _machineArch;

  /// הארכיטקטורות שנבחרו בהגדרות: x64 תמיד, ו-arm64 לפי בקשה.
  static Set<DefenderArch> selectedArchs(AppSettings settings) => {
        DefenderArch.x64,
        if (settings.defenderArm64) DefenderArch.arm64,
      };

  /// שורש הסריקה של [path]: שורש הכונן, ונתיב רשת כמו שהוא.
  static String scanTargetFor(String path) =>
      DefenderScanner.scanTargetFor(path);

  /// תיקיות שההורדה כותבת אליהן — לביטול ולשחזור.
  List<String> get mirrorDirs => [_mirror.defenderDir];

  DefenderMetadata? _metadata;
  bool _metadataLoaded = false;
  Future<void>? _loading;

  // ── הורדה (המחשב המקוון) ─────────────────────────────────────────────────

  bool isDownloading = false;
  String? downloadError;
  Object? downloadCause;

  /// טקסט השלב הנוכחי, או `null` כשאין.
  String? downloadStage;

  /// `0..1` על פני כל הארכיטקטורות, או `null` כשהגודל עוד לא ידוע.
  double? downloadFraction;

  bool get downloadFailed => downloadError != null;
  bool get storageFull => findStorageFull(downloadCause) != null;

  /// קורא את המטא-דאטה פעם אחת; עד אז [isDue] שקרי ו-[downloadBytesEstimate] אפס.
  Future<void> ensureLoaded() async {
    if (_metadataLoaded) return;
    // טעינה שנכשלה אינה נשמרת: הקריאה הבאה מנסה שוב.
    await (_loading ??= _reloadMetadata().whenComplete(() => _loading = null));
  }

  /// מקומי בלבד, בלי רשת: האם הגיע הזמן להוריד שוב.
  bool isDue(AppSettings settings, {DateTime? now}) {
    if (!settings.defenderUpdates || !_metadataLoaded) return false;
    // התיקייה בשימוש; הכללה בתוכנית הייתה דוחה את כל ההורדה.
    if (isApplying || isRemoving) return false;
    return DefenderMirror.isDue(
      metadata: _metadata,
      archs: selectedArchs(settings),
      now: now ?? DateTime.now(),
    );
  }

  /// גודל חבילה מלאה כשאין בכונן חבילה קודמת שמעידה עליו.
  static const int assumedPackageBytes = 230 * 1000 * 1000;

  /// גודל עדכון יומי כשאין בכונן עדכון קודם שמעיד עליו (נמדד: 8.5MB).
  static const int assumedDeltaBytes = 10 * 1000 * 1000;

  /// הערכה למשקלי ההתקדמות בלבד. מלאה חוזרת רק עם בסיס או מנוע חדש, ו-
  /// `deltaFrozen` הוא הסימן המוקדם היחיד לכך; אחרת [downloadRunBytes] מתקן.
  int downloadBytesEstimate(AppSettings settings) {
    if (!_metadataLoaded) return 0;
    return selectedArchs(settings)
        .fold(0, (sum, a) => sum + _estimateOf(a, settings));
  }

  int _estimateOf(DefenderArch arch, AppSettings settings) =>
      switch (_metadata?.packages[arch]) {
        final package?
            when package.deltaFrozen &&
                DefenderMirror.mayDownloadFull(
                  package,
                  settings.defenderRefreshDays,
                  DateTime.now(),
                ) =>
          package.sizeBytes,
        final package? => package.delta?.sizeBytes ?? assumedDeltaBytes,
        null => assumedPackageBytes,
      };

  final Map<DefenderArch, int> _runBytes = {};

  /// מה שההורדה הנוכחית (או האחרונה) מביאה: הגודל שהשרת דיווח, ועד אז הערכה.
  int? get downloadRunBytes => _runBytes.isEmpty
      ? null
      : _runBytes.values.fold<int>(0, (sum, bytes) => sum + bytes);

  /// לא זורקת: כשל נשמר ב-[downloadError], וביטול חוזר ללא שגיאה.
  Future<void> download(
    AppSettings settings, {
    required bool Function() isCancelled,
  }) async {
    if (isDownloading) return;
    if (isApplying || isRemoving) {
      AppLogger.maybeInstance?.info('הורדת חתימות Defender נדחתה: עדכון פעיל');
      return;
    }
    final t = AppL10n.strings.defender;
    final archs = selectedArchs(settings).toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    isDownloading = true;
    downloadError = null;
    downloadCause = null;
    downloadFraction = null;
    downloadStage = null;
    _runBytes
      ..clear()
      ..addAll({for (final arch in archs) arch: _estimateOf(arch, settings)});
    final seen = <(DefenderArch, DefenderPart), int>{};
    notifyListeners();

    double fractionOf(DefenderArch arch, double within) =>
        (archs.indexOf(arch) + within) / archs.length;

    var fullSeen = false;
    var part = DefenderPart.full;
    double within(double ratio) => switch (part) {
          DefenderPart.full => ratio * 0.95,
          DefenderPart.delta => fullSeen ? 0.95 + ratio * 0.05 : ratio,
        };

    try {
      await _mirror.sync(
        archs: archs.toSet(),
        refreshDays: settings.defenderRefreshDays,
        isCancelled: isCancelled,
        onResolving: (arch) {
          fullSeen = false;
          part = DefenderPart.full;
          downloadStage = t.checkingLatest(arch.fwlinkArch);
          downloadFraction = fractionOf(arch, 0);
          notifyProgress();
        },
        onDownloading: (arch, next) {
          part = next;
          if (next == DefenderPart.full) fullSeen = true;
        },
        onProgress: (arch, received, total) {
          downloadStage = part == DefenderPart.full
              ? t.downloadingPackage(arch.fwlinkArch)
              : t.downloadingDelta(arch.fwlinkArch);
          if (total > 0) {
            seen[(arch, part)] = total;
            _runBytes[arch] = (seen[(arch, DefenderPart.full)] ?? 0) +
                (seen[(arch, DefenderPart.delta)] ?? 0);
          }
          downloadFraction = fractionOf(
            arch,
            within(total > 0 ? (received / total).clamp(0.0, 1.0) : 0),
          );
          notifyProgress();
        },
      );
      for (final arch in archs) {
        if (!seen.keys.any((key) => key.$1 == arch)) _runBytes[arch] = 0;
      }
    } catch (e, st) {
      if (isCancelled()) {
        AppLogger.maybeInstance?.info('הורדת חתימות Defender בוטלה: $e');
      } else {
        downloadError = describeFailure(e);
        downloadCause = e;
        AppLogger.maybeInstance?.error('הורדת חתימות Defender נכשלה', e, st);
      }
    } finally {
      downloadStage = null;
      downloadFraction = null;
      isDownloading = false;
    }
    final before = packageForThisMachine?.newestVersion;
    await _reloadMetadata();
    if (packageForThisMachine?.newestVersion != before) lastApply = null;
    notifyListeners();
  }

  bool isRemoving = false;

  /// מוחק את החבילות מהכונן. זורקת כשהמחיקה נכשלת, או בזמן הורדה.
  Future<void> removeFromDrive() async {
    if (isDownloading || isApplying) {
      throw const DefenderDriveBusy();
    }
    isRemoving = true;
    notifyListeners();
    try {
      await _mirror.remove();
      _metadata = null;
      _metadataLoaded = true;
    } finally {
      isRemoving = false;
      notifyListeners();
    }
  }

  // ── עדכון במחשב הזה (המחשב המנותק) ───────────────────────────────────────

  DefenderMachineState? machineState;
  bool isApplying = false;

  /// מונוטוני: Defender עצמו או המשתמש עשויים לתקן את השעון באמצע.
  final Stopwatch _applyWatch = Stopwatch();

  Duration applyElapsed() => _applyWatch.elapsed;

  /// העדכון שרץ, או שיורץ, כולל את החבילה המלאה.
  bool get applyIsFull => applyPlan?.needsFull ?? false;

  /// עד כאן זה רגיל; אחריו המסך אומר שזה נמשך יותר, ולא שמשהו נכשל.
  static Duration usualApplyTime({required bool full}) =>
      Duration(minutes: full ? 5 : 1);

  bool isScanning = false;
  bool isStartingService = false;

  /// השירות של Defender עצור, ולכן עדכון לא יחול עד שיופעל.
  bool get serviceStopped => machineState?.serviceRunning == false;

  DateTime? get checkedAt => _metadata?.checkedAt;

  /// מתי ירדה החבילה האחרונה שבכונן, או `null` כשאין.
  DateTime? get newestPackageDownloadedAt {
    final packages = _metadata?.packages.values;
    if (packages == null || packages.isEmpty) return null;
    return packages.map((p) => p.downloadedAt).reduce(
          (a, b) => a.isAfter(b) ? a : b,
        );
  }

  bool get hasAnyPackage => _metadata?.packages.isNotEmpty ?? false;

  DefenderArch get thisMachineArch => switch (_machineArch()) {
        OtzariaArch.arm64 => DefenderArch.arm64,
        OtzariaArch.x64 => DefenderArch.x64,
      };

  /// החבילה שמתאימה למעבד של המחשב הזה, או `null` (גם מחוץ לווינדוס).
  DefenderPackage? get packageForThisMachine =>
      _isWindows ? _metadata?.packages[thisMachineArch] : null;

  String? get installedVersion => machineState?.signatureVersion;

  /// ימי לוח מאז שהחתימות הותקנו במחשב הזה, או `null` כשלא ידוע.
  int? daysSinceApplied({DateTime? now}) {
    final applied = machineState?.appliedAt;
    if (applied == null) return null;
    return DefenderMirror.calendarDaysBetween(applied, now ?? DateTime.now());
  }

  static const Duration _clockTolerance = Duration(days: 1);

  /// שעון המחשב מראה זמן שלפני חתימת החבילה שבכונן, ולכן הוא בוודאות מפגר.
  bool clockIsBehind({DateTime? now}) {
    final signed = packageForThisMachine?.newestSignedAt;
    return signed != null &&
        (now ?? DateTime.now()).add(_clockTolerance).isBefore(signed);
  }

  /// מה יורץ אם ילחצו עכשיו; `null` כשאין חבילה למחשב הזה.
  DefenderApplyPlan? get applyPlan {
    if (_runPlan case final plan?) return plan;
    final package = packageForThisMachine;
    if (package == null) return null;
    return DefenderApplyPlan.build(
      package: package,
      machine: machineState,
      defenderDir: _mirror.defenderDir,
    );
  }

  /// התוכנית שרצה עכשיו: באמצע הריצה המחשב כבר מעודכן חלקית.
  DefenderApplyPlan? _runPlan;

  /// הכונן מחזיק גרסה חדשה ממה שמותקן (או שהמותקן לא ידוע).
  bool get driveIsNewer => !(applyPlan?.isCurrent ?? true);

  /// העדכונים היומיים בכונן מושהים עד החבילה המלאה הבאה.
  bool get deltaFrozen => packageForThisMachine?.deltaFrozen ?? false;

  /// קורא את הכונן, ואת מצב Defender רק כשיש בכונן חבילה למחשב הזה.
  Future<void> load() async {
    if (isApplying) return;
    await _reloadMetadata();
    machineState =
        packageForThisMachine != null ? await _installer.machineState() : null;
    _dropStaleResult();
    notifyListeners();
  }

  /// "עודכן" כשיש שוב מה לעדכן, או כשל כשכבר אין — מצב שהשתנה מאז.
  void _dropStaleResult() {
    if ((lastApply is DefenderUpdated) == driveIsNewer) lastApply = null;
  }

  Future<void> _reloadMetadata() async {
    _metadata = await _mirror.load();
    _metadataLoaded = true;
  }

  /// אפשר ללחוץ "עדכון" עכשיו. אינו תלוי בעדכון אוצריא: אין ביניהם קובץ משותף.
  bool get canApply =>
      driveIsNewer &&
      !serviceStopped &&
      !isStartingService &&
      !isApplying &&
      !isScanning &&
      !isRemoving &&
      !isDownloading;

  /// התוצאה האחרונה, לדף ולמסך המשימה כאחד.
  DefenderApplyOutcome? lastApply;

  void clearLastApply() {
    if (lastApply == null) return;
    lastApply = null;
    notifyListeners();
  }

  Future<DefenderApplyOutcome>? _applying;

  /// לא זורקת: כל כשל חוזר כתוצאה.
  Future<DefenderApplyOutcome> applyFromDrive() =>
      _applying ??= _applyFromDrive().whenComplete(() => _applying = null);

  DefenderApplyOutcome _finishApply(DefenderApplyOutcome outcome) {
    isApplying = false;
    _runPlan = null;
    lastApply = outcome;
    notifyListeners();
    return outcome;
  }

  Future<DefenderApplyOutcome> _applyFromDrive() async {
    lastApply = null;
    if (isDownloading || isRemoving || isScanning || isStartingService) {
      return _finishApply(
        DefenderApplyFailed(AppL10n.strings.defender.applyBlockedBusy),
      );
    }
    final package = packageForThisMachine;
    final path = package?.pathIn(_mirror.defenderDir);
    if (package == null || path == null) {
      return _finishApply(
        DefenderApplyFailed(AppL10n.strings.defender.noPackageForThisComputer),
      );
    }
    isApplying = true;
    _applyWatch
      ..reset()
      ..start();
    notifyListeners();
    DefenderApplyOutcome outcome;
    DefenderMachineState? before;
    try {
      machineState = before = await _installer.machineState();
      outcome = serviceStopped
          ? DefenderApplyFailed(AppL10n.strings.defender.serviceStoppedBody)
          : await _installer.apply(
              _runPlan = applyPlan!,
              onFallback: (plan) {
                _runPlan = plan;
                notifyListeners();
              },
            );
    } catch (e, st) {
      AppLogger.maybeInstance?.error('עדכון Defender נכשל', e, st);
      outcome = DefenderApplyFailed(describeFailure(e));
    }
    try {
      machineState = await _installer.machineState();
    } catch (_) {}
    _applyWatch.stop();
    _logApply(package, before, outcome);
    return _finishApply(outcome);
  }

  /// היומן נוסע בכונן, והוא העדות היחידה למה שקרה במחשב המנותק.
  void _logApply(
    DefenderPackage package,
    DefenderMachineState? before,
    DefenderApplyOutcome outcome,
  ) {
    String state(DefenderMachineState? s) => s == null
        ? 'unreadable'
        : 'sig=${s.signatureVersion} base=${s.baseVersion} '
            'engine=${s.engineVersion} service=${s.serviceRunning}';
    final (failed, result) = switch (outcome) {
      DefenderUpdated(:final version) => (false, 'updated $version'),
      DefenderAlreadyCurrent() => (false, 'already current'),
      DefenderDeclined() => (false, 'declined'),
      DefenderDamaged(:final message) => (true, 'damaged: $message'),
      DefenderSignatureInvalid(:final message, :final inconclusive) => (
          true,
          'signature (inconclusive=$inconclusive): $message',
        ),
      DefenderApplyFailed(:final message, :final exitCode) => (
          true,
          'failed (exit=$exitCode): $message',
        ),
    };
    final line = '$result | took=${_applyWatch.elapsed.inSeconds}s | '
        'drive=${package.newestVersion} full=${package.version} '
        'engine=${package.engineVersion} signedAt=${package.newestSignedAt} | '
        'before: ${state(before)} | after: ${state(machineState)}';
    if (failed) {
      AppLogger.maybeInstance?.warn('עדכון Defender: $line');
    } else {
      AppLogger.maybeInstance?.info('עדכון Defender: $line');
    }
  }

  /// לא זורקת: כל כשל חוזר כתוצאה.
  Future<DefenderServiceOutcome> startService() async {
    if (isStartingService || isApplying) return const DefenderServiceFailed();
    isStartingService = true;
    notifyListeners();
    DefenderServiceOutcome outcome;
    try {
      outcome = await _installer.startService();
    } catch (e, st) {
      AppLogger.maybeInstance?.error('הפעלת שירות Defender נכשלה', e, st);
      outcome = const DefenderServiceFailed();
    }
    try {
      machineState = await _installer.machineState();
    } catch (_) {}
    isStartingService = false;
    notifyListeners();
    return outcome;
  }

  Future<DefenderScanOutcome> scan(String target) async {
    if (isScanning || isApplying) return const DefenderScanCancelled();
    isScanning = true;
    notifyListeners();
    DefenderScanOutcome outcome;
    try {
      outcome = await _scanner.scan(target);
    } catch (e, st) {
      AppLogger.maybeInstance?.error('סריקת Defender נכשלה', e, st);
      outcome = DefenderScanFailed(describeFailure(e));
    }
    isScanning = false;
    notifyListeners();
    return outcome;
  }

  void cancelScan() => _scanner.cancel();

  @override
  void dispose() {
    _scanner.cancel();
    _mirror.dispose();
    super.dispose();
  }
}
