import 'dart:async';

import 'package:error_reports_manager/error_reports_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';

import '../app_report/app_report_draft_store.dart';
import '../app_report/launcher_crash_session.dart';
import '../app_report/launcher_report_collector.dart';
import '../self_update/launcher_version.dart';
import '../services/app_logger.dart';
import '../settings/settings_controller.dart';
import 'dispose_guard.dart';

class AppReportsController extends ChangeNotifier with DisposeGuard {
  AppReportsController({
    required this.service,
    required this.collector,
    required this.settings,
    required this.logsDirectory,
    AutoCrashReportThrottle? throttle,
    AppReportRedactor? redactor,
    this.appVersion = launcherVersion,
    String? host,
    this.isProcessAlive,
    this.drafts,
  })  : host = host ?? UncleanExitDetector.localHost(),
        throttle = throttle ?? AutoCrashReportThrottle.inLogs(logsDirectory),
        redactor = redactor ?? AppReportRedactor.fromPlatform() {
    _changes = service.changes.listen((_) => unawaited(refresh()));
  }

  /// התור ב-`<stateDir>/reports/launcher`, הנעילה והמגבלה ליד היומן. הטיוטה
  /// ב-[machineDir] — לא מוסתרת ועם צילומי מסך, ולכן לעולם לא על הכונן.
  factory AppReportsController.forState({
    required String stateDir,
    required String logsDirectory,
    required SettingsController settings,
    String? machineDir,
  }) {
    late final AppReportsController controller;
    controller = AppReportsController(
      service: AppReportService(
        directory: AppReportService.dirIn(stateDir),
        log: (message) => AppLogger.maybeInstance?.warn(message),
      ),
      collector: LauncherReportCollector(
        logsDirectory: logsDirectory,
        state: () => controller.stateProvider(),
      ),
      settings: settings,
      logsDirectory: logsDirectory,
      drafts:
          machineDir == null ? null : AppReportDraftStore.inState(machineDir),
    );
    return controller;
  }

  final AppReportService service;

  /// הטיוטה של הדיווח הידני; `null` = הטופס בלי טיוטות.
  final AppReportDraftStore? drafts;
  final AppReportAttachmentsCollector collector;
  final SettingsController settings;
  final String logsDirectory;
  final AutoCrashReportThrottle throttle;
  final AppReportRedactor redactor;
  final String appVersion;

  /// בדיקת תהליך מוזרקת; `null` = הבדיקה האמיתית של המערכת.
  final bool Function(int pid)? isProcessAlive;

  /// שם המחשב — מפתח הכתובת השמורה (ראו `AppSettings.reportSenderEmails`).
  final String host;

  /// מצב המודולים לאבחון; `AppSession` מציב אותו, כי שם חיים המודולים.
  Map<String, dynamic> Function() stateProvider = () => const {};

  late final StreamSubscription<void> _changes;

  int _pendingCount = 0;
  int _sentTotal = 0;
  int get pendingCount => _pendingCount;
  int get sentTotal => _sentTotal;

  AppCrashReportMode get crashMode => settings.settings.crashReportMode;

  /// הכתובת השמורה, המשותפת לטופס ולשליחה האוטומטית.
  String get savedEmail =>
      (settings.settings.reportSenderEmails[host] ?? '').trim();

  Future<void> setCrashMode(AppCrashReportMode mode) async {
    if (mode == crashMode) return;
    await settings.update(settings.settings.copyWith(crashReportMode: mode));
  }

  Future<void> saveEmail(String email) async {
    final trimmed = email.trim();
    if (trimmed.isEmpty || trimmed == savedEmail) return;
    await settings.update(
      settings.settings.copyWith(
        reportSenderEmails: {
          ...settings.settings.reportSenderEmails,
          host: trimmed,
        },
      ),
    );
  }

  Future<void> refresh() async {
    try {
      final (pending, sent) = await (
        service.getPendingReportsCount(),
        service.getSentReportsTotal(),
      ).wait;
      if (isDisposed) return;
      _pendingCount = pending;
      _sentTotal = sent;
      notifyListeners();
    } catch (error) {
      AppLogger.maybeInstance?.warn('קריאת תור הדיווחים נכשלה: $error');
    }
  }

  /// שליחה מיידית של התור ואחת לחמש דקות — כמו `startAutomaticFlush` באוצריא.
  void startBackground() {
    unawaited(refresh());
    service.startAutomaticFlush();
  }

  /// זיהוי קריסה של ההפעלה הקודמת ופתיחת הנעילה של הנוכחית; ההחלטה מה
  /// לעשות — לפי ההגדרה. נקרא אחרי הפריים הראשון (AGENTS §5.9).
  Future<CrashReportOutcome?> runCrashCheck({
    required Future<bool> Function(CrashCandidate candidate) showPrompt,
  }) async {
    try {
      final candidate = await LauncherCrashSession.begin(
        logsDirectory: logsDirectory,
        version: appVersion,
        isProcessAlive: isProcessAlive,
      );
      if (candidate == null) return null;
      AppLogger.maybeInstance?.warn(
        'ההפעלה הקודמת נסגרה באופן לא צפוי: ${candidate.signature}',
      );
      return await crashFlow(showPrompt: showPrompt, candidate: candidate)
          .handle(candidate);
    } catch (error, stack) {
      AppLogger.maybeInstance?.error('בדיקת הקריסה נכשלה', error, stack);
      return null;
    }
  }

  AppReportAttachmentsCollector collectorForCrash(CrashCandidate candidate) {
    final reports = collector;
    return reports is LauncherReportCollector
        ? reports.forCrash(candidate)
        : reports;
  }

  @visibleForTesting
  CrashReportFlow crashFlow({
    required Future<bool> Function(CrashCandidate candidate) showPrompt,
    CrashCandidate? candidate,
  }) =>
      CrashReportFlow(
        showPrompt: showPrompt,
        service: service,
        collector: candidate == null ? collector : collectorForCrash(candidate),
        throttle: throttle,
        readMode: () => crashMode,
        savedEmail: () => savedEmail,
        appVersion: appVersion,
        fallbackTitle: AppL10n.strings.appReports.crashFallbackTitle,
        redactor: redactor,
      );

  @override
  void dispose() {
    unawaited(_changes.cancel());
    service.dispose();
    super.dispose();
  }
}
