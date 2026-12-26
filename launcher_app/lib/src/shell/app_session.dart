import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:error_reports_manager/error_reports_manager.dart'
    show CrashReportOutcome;
import 'package:flutter/widgets.dart';
import 'package:library_manager/library_manager.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart' show WriteBehindPool;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart'
    show PluginsManager, StorePlugin;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show DiskSpaceProbe;

import '../app_report/launcher_crash_session.dart';
import '../controllers/android_module_controller.dart';
import '../controllers/app_reports_controller.dart';
import '../controllers/auto_install_flow.dart';
import '../controllers/custom_apps_controller.dart';
import '../controllers/defender_module_controller.dart';
import '../controllers/download_plan.dart';
import '../controllers/error_reports_controller.dart';
import '../controllers/faq_controller.dart';
import '../controllers/launcher_update_controller.dart';
import '../controllers/launcher_update_flow.dart';
import '../controllers/library_module_controller.dart';
import '../controllers/mirror_download_flow.dart';
import '../controllers/otzaria_module_controller.dart';
import '../controllers/plugins_module_controller.dart';
import '../controllers/search_feedback_controller.dart';
import '../controllers/shell_module_ports.dart';
import '../flows/update_here_flow.dart';
import '../self_update/launcher_self_updater.dart';
import '../services/after_launcher_update_store.dart';
import '../services/app_logger.dart';
import '../services/app_paths.dart';
import '../services/background_priority.dart';
import '../services/byte_size.dart';
import '../services/drive_mode.dart';
import '../services/elevation.dart';
import '../services/file_reveal.dart';
import '../services/mirror_junk_sweeper.dart';
import '../services/notices_seen_store.dart';
import '../services/report_offer_coordinator.dart';
import '../services/search_feedback_auto_sync.dart';
import '../services/sleep_inhibitor.dart';
import '../settings/app_settings.dart';
import '../settings/safer_mode.dart';
import '../settings/settings_controller.dart';
import '../widgets/ui_snack.dart';
import 'download_failure.dart';
import 'home_guidance.dart' show FoundNothing, GuidanceItem, deriveHomeGuidance;
import 'home_guidance_session.dart' show guidanceFactsFromSession, onlineState;
import 'session_prompts.dart';
import 'shell_tasks.dart';

/// קבצים זמניים שהורדה שנקטעה (קריסה, סגירה) השאירה במחשב הזה.
void _sweepDriveWriteSpill() {
  WriteBehindPool.sweepStaleSpill();
  sweepStalePartsScratch();
}

/// המצב והזרימות של הרצה אחת: המודולים, הבדיקות, ההורדה והדגלים שחוסמים
/// יציאה. כל מה שדורש `BuildContext` עובר דרך [prompts].
class AppSession extends ChangeNotifier {
  AppSession({
    required this.dataDir,
    required this.stateDir,
    required this.settings,
    required this.prompts,
    this.readOnly = false,
    this.driveFull = false,
    this.mirrorLocked = false,
    String? prefsDir,
    this.runningLocator = const RunningOtzariaLocator(),
    NoticesSeenStore? noticesStore,
    this.appReports,
    SleepInhibitor? sleepInhibitor,
    @visibleForTesting BackgroundPriority? backgroundPriority,
    @visibleForTesting
    OtzariaLauncher otzariaLauncher = const OtzariaLauncher(),
    SearchFeedbackController? searchFeedback,
    ErrorReportsController? errorReports,
    @visibleForTesting OtzariaManager? otzariaManager,
    @visibleForTesting AndroidUpdateManager? androidManager,
    @visibleForTesting LibraryManager? libraryManager,
    @visibleForTesting PluginsManager? pluginsManager,
    @visibleForTesting LauncherSelfUpdater? launcherUpdater,
    @visibleForTesting DefenderModuleController? defender,
    @visibleForTesting AfterLauncherUpdateStore? afterLauncherUpdate,
    @visibleForTesting this.closeDeliveryPatience = const Duration(seconds: 10),
    @visibleForTesting WriteBehindPool? driveWrites,
  })  : _prefsDir = prefsDir,
        _noticesStore = noticesStore,
        _injectedDriveWrites = driveWrites,
        _injectedAfterLauncherUpdate = afterLauncherUpdate,
        _injectedSleepInhibitor = sleepInhibitor,
        _backgroundPriority =
            backgroundPriority ?? BackgroundPriority.instance {
    _android = AndroidModuleController(
      dataDir: dataDir,
      stateDir: stateFilesDir,
      readOnly: readOnly,
      mirrorLocked: mirrorLocked,
      manager: androidManager,
    )
      ..blockedElsewhere = (() => exitPending || _closing)
      ..addListener(_onChange);
    _otzaria = OtzariaModuleController(
      dataDir: dataDir,
      stateDir: stateFilesDir,
      runningLocator: runningLocator,
      launcher: otzariaLauncher,
      manager: otzariaManager,
      pendingLaunchUri: () async =>
          _library.hasPendingReindex ? OtzariaDeepLinks.libraryReindex : null,
      onLaunchUriDelivered: () => _library.markReindexRequestDelivered(),
      isLibraryApplying: () => _library.isApplying,
    )..addListener(_onChange);
    _library = LibraryModuleController(
      dataDir: dataDir,
      stateDir: stateFilesDir,
      otzariaLaunchPath: () async => _otzaria.launchPath,
      otzariaAppVersion: () async => _otzaria.currentVersion,
      mirroredReadableDbSchema: () => _otzaria.mirroredReadableDbSchema(),
      mirroredAppTags: () => _otzaria.mirroredAppTags(),
      mirroredOtzariaUpdate: () async =>
          _otzaria.status == OtzariaModuleStatus.updateAvailable
              ? _otzaria.latestVersion
              : null,
      instanceLock: const OtzariaInstanceLock(),
      mirrorReadOnly: readOnly,
      otzariaHandoff: _otzaria,
      partsScratchReserveBytes: () => _driveWrites?.maxPendingBytes ?? 0,
      manager: libraryManager,
    )..addListener(_onChange);
    _plugins = PluginsModuleController(
      mirrorRootDir: p.join(dataDir, 'mirror'),
      stateDir: stateFilesDir,
      prefsDir: readOnly ? dataDir : this.prefsDir,
      groupsReadOnly: readOnly,
      otzariaLaunchPath: () async => _otzaria.launchPath,
      locatePluginsDb: PluginsModuleController.locateOtzariaPluginsDb,
      mirroredAppVersions: () async => [
        if (_otzaria.latestVersion != null) _otzaria.latestVersion!,
      ],
      installedAppVersion: () async =>
          _otzaria.currentVersion ?? _otzaria.latestVersion,
      ensureAppVersionsKnown: _otzaria.ensureChecked,
      isOtzariaRunning: () => _otzaria.refreshRunningState(),
      manager: pluginsManager,
    )
      ..syncBlockedElsewhere = (() => pluginSyncBlockedElsewhere)
      ..mirrorWrittenElsewhere =
          (() => mirrorBeingWritten.contains(MirrorComponent.plugins))
      ..addListener(_onChange);
    _installDone = _plugins.installCompletions.listen((name) {
      if (isActive) {
        UiSnack.showSuccess(AppL10n.strings.plugins.installDoneSnack(name));
      }
    });
    _installRejected = _plugins.installRejections.listen((entry) {
      if (!isActive) return;
      final t = AppL10n.strings.plugins;
      if (entry.report.cancelled) {
        UiSnack.show(t.installCancelledSnack(entry.name));
      } else {
        UiSnack.showError(
          t.installRejectedSnack(entry.name, entry.report.message),
        );
      }
    });
    _customApps = CustomAppsController(
      mirrorRootDir: p.join(dataDir, 'mirror'),
      stateDir: stateFilesDir,
      trustFilePath: _customAppsTrustFile(),
    )..addListener(_onChange);
    _launcherUpdate =
        LauncherUpdateController(dataDir: dataDir, updater: launcherUpdater)
          ..addListener(_onChange);
    _defender = (defender ??
        DefenderModuleController(mirrorRootDir: p.join(dataDir, 'mirror')))
      ..addListener(_onChange);
    _faq = FaqController(
      dataDir: this.prefsDir,
      readOnlyDriveDir: readOnly ? dataDir : null,
    );
    _errorReports = (errorReports ??
        ErrorReportsController.forDrive(
          stateDir: stateDir,
          dataDir: dataDir,
          stateFilesDir: stateFilesDir,
          launchPath: () async => _otzaria.launchPath,
        ))
      ..addListener(_onReportsChange);
    _searchFeedback = (searchFeedback ??
        SearchFeedbackController.forDrive(
          dataDir: dataDir,
          stateDir: stateDir,
          stateFilesDir: stateFilesDir,
          launchPath: () async => _otzaria.launchPath,
          runningLocator: runningLocator,
        ))
      ..addListener(_onReportsChange);
  }

  /// התיקייה שלצד התוכנה — המראה, כלומר המקור שממנו קוראים ומתקינים.
  final String dataDir;

  /// לאן נכתבים לוג, הגדרות ומצב — ראו [AppPaths.stateDir].
  final String stateDir;

  String get stateFilesDir => p.join(stateDir, AppPaths.logsDirName);

  final String? _prefsDir;

  /// היכן ההגדרות וה-FAQ — ראו [AppPaths.prefsDir].
  String get prefsDir => _prefsDir ?? stateDir;

  /// מקור ההורדות כבוי (כונן מוגן או `mirror/` נעולה).
  final bool readOnly;
  final bool driveFull;

  /// `mirror/` נעולה אך תיקיות הנתונים כתיבות — ראו [AppPaths.mirrorLocked].
  final bool mirrorLocked;

  /// איסוף ושליחה של דוחות ומשוב כבויים רק כשגם הנתונים אינם כתיבים.
  bool get reportsBlocked =>
      reportsBlockedFor(readOnly: readOnly, mirrorLocked: mirrorLocked);
  final SettingsController settings;
  final SessionPrompts prompts;
  final RunningOtzariaLocator runningLocator;

  /// כמה סגירה שאושרה ממתינה למסירות לפני שהיא מציעה לחזור לכלי.
  final Duration closeDeliveryPatience;

  /// `null` בבדיקות: הוא מפעיל טיימר שליחה ופונה לרשת.
  final AppReportsController? appReports;

  final NoticesSeenStore? _noticesStore;
  final SleepInhibitor? _injectedSleepInhibitor;

  late final SleepInhibitor _sleepInhibitor =
      _injectedSleepInhibitor ?? SleepInhibitor();
  final BackgroundPriority _backgroundPriority;
  void Function()? _releaseBackground;
  late final OtzariaModuleController _otzaria;
  late final AndroidModuleController _android;
  late final LibraryModuleController _library;
  late final PluginsModuleController _plugins;
  late final StreamSubscription<String> _installDone;
  late final StreamSubscription<Object?> _installRejected;
  late final CustomAppsController _customApps;
  late final LauncherUpdateController _launcherUpdate;
  late final DefenderModuleController _defender;
  late final FaqController _faq;
  late final ErrorReportsController _errorReports;
  late final SearchFeedbackController _searchFeedback;

  late final NoticesSeenStore _notices =
      _noticesStore ?? NoticesSeenStore(stateFilesDir);

  /// אימות אחד מלווה את כל ההרצה — ראו `SaferModeGate`.
  late final SaferModeGate saferMode = SaferModeGate(settings);

  OtzariaModuleController get otzaria => _otzaria;
  AndroidModuleController get android => _android;
  LibraryModuleController get library => _library;
  PluginsModuleController get plugins => _plugins;
  CustomAppsController get customApps => _customApps;
  LauncherUpdateController get launcherUpdate => _launcherUpdate;
  DefenderModuleController get defender => _defender;
  FaqController get faq => _faq;
  ErrorReportsController get errorReports => _errorReports;
  SearchFeedbackController get searchFeedback => _searchFeedback;
  NoticesSeenStore get notices => _notices;

  /// מסכי המשימה (הורדה, עדכון כאן) — המסגרת מציגה אותם בשכבה מעל הגוף.
  final ShellTasks tasks = ShellTasks();

  bool _disposed = false;
  bool get isActive => !_disposed;

  Future<void> _errorReportsIntro = Future<void>.value();
  Future<void>? _semanticAnswerLoad;

  /// `null` — עוד לא נקרא; עד אז הבית שקט, בלי "עדכון" שמהבהב בעלייה.
  bool? _semanticConsentAnswered;
  bool _reportsIntroPending = false;
  bool _autoInstallSkipped = false;
  int _errorReportsToCollect = 0;
  bool _reportsSawOtzariaRunning = false;
  int _reportCountRevision = 0;
  DateTime? _checkedAt;

  /// "מה התחדש" כבר מוצג בדף הכלי, ולכן אישור ההתקנה לא חוזר עליו.
  bool _whatsNewAlreadyShown = false;

  bool _elevationPending = false;
  bool _elevationDismissed = false;
  bool _legacyReportsNotice = false;
  bool _isCheckingOnline = false;
  bool _checkingNow = false;
  bool _markingPluginsVisited = false;
  bool _uploadingReports = false;
  bool _reportsStopRequested = false;

  bool get isCheckingOnline => _isCheckingOnline;

  /// "הורדה" שלא מצאה מה להביא — הבית אומר זאת במקום מסך משימה. נמחק בבדיקה,
  /// בהורדה הבאה ובשינוי הגדרות.
  FoundNothing? get foundNothing => _foundNothing;
  FoundNothing? _foundNothing;
  AppSettings? _appliedSettings;

  /// "לשאול כל פעם" ויש חיפוש חכם להוריד — שורה משנית בבית ובדף הספרייה.
  bool get onlineSemanticOffer =>
      !readOnly &&
      settings.settings.downloadsLibrary &&
      _library.onlineSemanticOffer;

  /// המקום הפנוי בכונן, ליד רשימת ההורדה בבית. נמדד אחרי בדיקה ברשת ואחרי
  /// הורדה; `null` עד אז או כשהמדידה נכשלה.
  int? get driveFreeBytes => _driveFreeBytes;
  int? _driveFreeBytes;

  /// ב-isolate: ב-macOS המדידה מריצה `df`, ותהליך חוסם את ה-UI (§5.9).
  Future<void> _measureDriveFree() async {
    int? free;
    Object? failure;
    try {
      free = await _freeBytesInIsolate(dataDir);
    } catch (e) {
      failure = e;
    }
    if (!isActive) return;
    if (failure != null) {
      AppLogger.instance.info('מדידת המקום הפנוי בכונן לא הצליחה: $failure');
    }
    _update(() => _driveFreeBytes = free);
  }

  // סטטית: סגור בתוך מתודה async היה לוכד את ה-Future שלה, שאינו נשלח ל-isolate.
  static Future<int?> _freeBytesInIsolate(String dir) =>
      Isolate.run(() => DiskSpaceProbe.freeBytesFor(dir));

  /// בדיקה רצה — "בדוק עכשיו", הבדיקה שבעלייה, או בדיקה ברשת.
  bool get isCheckingNow => _checkingNow || _isCheckingOnline;

  /// משימה ארוכה חוסמת את "בדוק עכשיו" — אותו תנאי לקישור, לכפתור ולפעולה.
  bool get checkNowBlocked => longTaskRunning;

  /// תורי דיווחים ישנים שלא הועברו — הסבר בבית עד "הבנתי".
  bool get showsLegacyReportsNotice => _legacyReportsNotice;

  /// ההסבר החד-פעמי על הדיווחים: הודעה בבית עד "הבנתי".
  bool get showsReportsIntro => _reportsIntroPending;

  /// ההתקנה האוטומטית דילגה כי אוצריא הייתה פתוחה — הודעה קבועה בבית.
  bool get autoInstallSkipped => _autoInstallSkipped;

  /// כמה דיווחים ממתינים באוצריא לאיסוף — המונה של אריח הדיווחים.
  int get reportsToCollect => _errorReportsToCollect;
  int get errorReportsToCollect => _errorReportsToCollect;

  /// הבדיקה האחרונה, מקומית או ברשת — "נבדק ב-" בתחתית הבית.
  DateTime? get lastCheckedAt => [
        _checkedAt,
        _otzaria.onlineCheckedAt,
        _library.onlineCheckedAt,
        _plugins.onlineCheckedAt,
      ].whereType<DateTime>().fold<DateTime?>(
            null,
            (latest, at) => latest == null || at.isAfter(latest) ? at : latest,
          );
  bool get uploadingReports => _uploadingReports;

  /// נגזר מהקונטרולר ולא מועתק: העתק נשאר תקוע על "פתוחה" אחרי שנסגרה.
  bool get otzariaIsRunning => _otzariaIsRunning;
  bool get _otzariaIsRunning => _otzaria.isRunning;

  static const Duration _runningPollInterval = Duration(seconds: 3);
  static const Duration _runningWatchSlice = Duration(minutes: 1);
  Timer? _runningPoll;
  Future<void>? _runningWatch;

  late final OtzariaModulePort _otzariaPort = OtzariaModulePort(
    _otzaria,
    onInstalled: _refreshAfterAppInstall,
  );

  Future<void> _refreshAfterAppInstall() async {
    if (!isActive) return;
    await Future.wait([
      _library.checkForUpdate(fresh: true),
      _plugins.refreshInstalled(),
    ]);
  }

  late final LibraryModulePort _libraryPort = LibraryModulePort(_library);
  late final PluginsModulePort _pluginsPort = PluginsModulePort(_plugins);
  late final DefenderModulePort _defenderPort = DefenderModulePort(_defender);

  late final MirrorDownloadFlow _downloads = MirrorDownloadFlow(
    app: _otzariaPort,
    library: _libraryPort,
    plugins: _pluginsPort,
    defender: _defenderPort,
    host: _SessionDownloadHost(this),
    driveWrites: _driveWrites == null ? null : _throughDriveWrites,
    dropDriveWrites: _dropDriveWrites,
    resumeDriveWrites: _driveWrites?.resumeWrites,
  );

  final WriteBehindPool? _injectedDriveWrites;
  late final WriteBehindPool? _driveWrites =
      _injectedDriveWrites ?? _newDriveWrites();

  /// הלוג מעיד כמה נזרק: בלי זה "הסגירה לקחה זמן" לא מסבירה דבר.
  void _dropDriveWrites() {
    final dropped = _driveWrites?.abandonPending();
    if (dropped == null) return;
    AppLogger.maybeInstance?.info(
      'עצירת הכתיבה לכונן: נזרקו ${formatBytes(dropped)} שעוד לא נכתבו',
    );
  }

  /// תור הכתיבה לכונן נשלף. הקובץ הזמני שלו בדיסק המקומי מקבל עד חצי מהמקום
  /// הפנוי שם ולא יותר מ-4GiB; מעבר לזה ההורדה מחכה לכונן.
  WriteBehindPool? _newDriveWrites() {
    if (!isRemovableDrive(dataDir)) return null;
    const cap = 4 * 1024 * 1024 * 1024;
    final free = DiskSpaceProbe.freeBytesFor(Directory.systemTemp.path);
    final half = free == null ? cap ~/ 4 : free ~/ 2;
    return WriteBehindPool(maxPendingBytes: half < cap ? half : cap);
  }

  Future<void> _throughDriveWrites(Future<void> Function() step) =>
      _driveWrites!.runZoned(
        step,
        shouldWrap: (path) => p.isWithin(dataDir, path),
      );

  late final UpdateHereFlow _updateHere = UpdateHereFlow(
    app: _otzariaPort,
    library: _libraryPort,
    plugins: _pluginsPort,
    host: _SessionUpdateHost(this),
  );

  late final LauncherUpdateFlow _launcherFlow = LauncherUpdateFlow(
    launcher: LauncherUpdatePort(_launcherUpdate),
    downloads: _downloads,
    host: _SessionLauncherHost(this),
  );

  late final AutoInstallFlow _autoInstall = AutoInstallFlow(
    library: _libraryPort,
    app: _otzariaPort,
    isOtzariaRunning: refreshProcessState,
    isDownloading: () => _downloads.isDownloading,
    exitPending: () => exitPending,
    isActive: () => isActive,
  );

  late final ReportOfferCoordinator _offers = ReportOfferCoordinator(
    isTaskRunning: () =>
        exitWouldInterrupt || _downloads.isPreparing || tasks.anyRunning,
    isActive: () => isActive,
    prepare: _prepareOffer,
    runDialog: prompts.runDialog,
    perform: recountReportsToCollect,
    onResume: () {
      if (!reportsBlocked) _feedbackSync.resume();
    },
    onStateChanged: () {
      if (isActive) notifyListeners();
    },
  );

  late final SearchFeedbackAutoSync _feedbackSync = SearchFeedbackAutoSync(
    run: _syncSearchFeedback,
    isBusy: () => _offers.busy,
  );
  final Completer<void> _firstFrame = Completer<void>();

  bool get isDownloading => _downloads.isDownloading;
  bool get isCancellingDownload => _downloads.isCancelling;

  /// מה יורד עכשיו ומה כבר הסתיים — למסך ההתקדמות.
  Set<MirrorComponent> get runningDownloads => _downloads.runningComponents;
  Set<MirrorComponent> get finishedDownloads => _downloads.finishedComponents;

  /// מה שכל רכיב צפוי להוריד לפי הבדיקה ברשת; רכיב שגודלו לא ידוע חסר.
  Map<MirrorComponent, int> get expectedDownloadBytes {
    final plan = _downloads.activePlan;
    if (plan == null) return const {};
    final s = settings.settings;
    final app = _otzaria.onlineDownloadBytes;
    final plugins = [
      if (plan.runsPlugins(s)) _plugins.onlineStatus?.pendingBytes,
      if (plan.runsStoreApp(s)) _plugins.storeAppOnline?.sizeBytes,
    ];
    final pluginBytes = plugins.contains(null)
        ? 0
        : plugins.fold<int>(0, (sum, bytes) => sum + bytes!);
    return {
      if (app != null && plan.runsApp(s)) MirrorComponent.app: app,
      if (pluginBytes > 0) MirrorComponent.plugins: pluginBytes,
      if (_downloads.activeComponents.contains(MirrorComponent.defender))
        MirrorComponent.defender: _defender.downloadBytesEstimate(s),
    };
  }

  /// העבודה שבעלייה. נפרד מהבנאי כדי שבדיקות יוכלו לבנות סשן בלי להריץ אותה.
  void start() {
    LauncherCrashSession.closeGuard = confirmClose;
    unawaited(Isolate.run(_sweepDriveWriteSpill).catchError((_) {}));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _firstFrame.complete();
      // The scene is submitted before post-frame callbacks finish.
      scheduleMicrotask(() {
        if (isActive) _startAfterFrame();
      });
    });
  }

  void _startAfterFrame() {
    final s = settings.settings;
    unawaited(_faq.load());
    // ספירה בלבד — גם בכונן מוגן, כדי שהבית יאמר שיש בו דיווחים.
    unawaited(_errorReports.refreshOutbox());
    if (!reportsBlocked) _errorReports.startAutomaticPluginUpload();
    _errorReportsIntro = _loadReportsIntro();
    unawaited(loadSemanticConsentAnswer());
    settings.addListener(_onChange);
    _applySettings(s);

    unawaited(_plugins.load());
    unawaited(_customApps.load());
    unawaited(_defender.load());
    if (s.autoCheckUpdates) {
      _startupLocal.complete(_asCheck(checkAll).catchError((_) {}));
    } else {
      unawaited(refreshProcessState());
      unawaited(_launcherFlow.checkMirror());
      final local = _asCheck(() async {
        await _otzaria.ensureChecked();
        await _library.reconcileOtzariaHandoff();
        if (!isActive) return;
        _markChecked();
      });
      _startupLocal.complete(local.catchError((_) {}));
      unawaited(local.then((_) {
        _requestFeedbackSync();
        return _offers.request();
      }));
    }
    var crashCheck = Future<void>.value();
    if (appReports case final reports?) {
      reports.stateProvider = _reportState;
      crashCheck = _startReports(reports);
    }
    final online = s.autoCheckUpdates ? checkOnline() : Future<void>.value();
    _startupOnlineDone = false;
    _startupOnline = online.catchError((_) {}).whenComplete(() {
      if (isActive) _update(() => _startupOnlineDone = true);
    });
    final scope = _askPersonalScopeAfter(crashCheck);
    unawaited(scope);
    if (!readOnly) unawaited(_resumeAfterLauncherUpdate(scope));
    unawaited(
      Future.wait([_startupLocal.future, _startupOnline])
          .then((_) => registerPendingMachine()),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _wakeSynchronization?.call();
    _sleepInhibitor.dispose();
    _setBackground(false);
    if (LauncherCrashSession.closeGuard == confirmClose) {
      LauncherCrashSession.closeGuard = null;
    }
    _runningPoll?.cancel();
    _offers.dispose();
    _feedbackSync.dispose();
    unawaited(_installDone.cancel());
    unawaited(_installRejected.cancel());
    settings.removeListener(_onChange);
    _android.removeListener(_onChange);
    _otzaria.removeListener(_onChange);
    _library.removeListener(_onChange);
    _plugins.removeListener(_onChange);
    _customApps.removeListener(_onChange);
    _launcherUpdate.removeListener(_onChange);
    _defender.removeListener(_onChange);
    _errorReports.removeListener(_onReportsChange);
    _searchFeedback.removeListener(_onReportsChange);
    _android.dispose();
    _otzaria.dispose();
    _library.dispose();
    _plugins.dispose();
    _customApps.dispose();
    _launcherUpdate.dispose();
    _defender.dispose();
    _errorReports.dispose();
    _searchFeedback.dispose();
    _faq.dispose();
    tasks.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) {
    change();
    if (isActive) notifyListeners();
  }

  void _onChange() {
    if (!isActive) return;
    _syncSleepInhibition();
    final running = _otzariaIsRunning;
    if (running != _reportsSawOtzariaRunning) {
      _reportsSawOtzariaRunning = running;
      _reportCountRevision++;
      // The initial local check requests its own count.
      if (running && _checkedAt != null) unawaited(_offers.request());
    }
    _offers.onRunningState(running: running);
    if (!reportsBlocked) _feedbackSync.onRunningState(running: running);
    _offers.resume();
    _applySettings(settings.settings);
    _syncRunningPoll();
    notifyListeners();
  }

  void _onReportsChange() {
    if (!isActive) return;
    _syncSleepInhibition();
    _offers.resume();
  }

  /// תוספים חדשים בכונן שהבית עוד לא הזכיר — פס בבית עד הכניסה לחנות.
  List<StorePlugin> get newPluginsForHome =>
      _plugins.status == PluginsModuleStatus.ready
          ? _plugins.newPluginsForHome
          : const [];

  /// תוספים חדשים שהסינון מחכה להחלטה עליהם. הבחירה צריכה רשת, ולכן רק במחשב
  /// שהוכיח בריצה הזו שהוא מקוון; נשאר עד שהמשתמש מחליט.
  List<StorePlugin> get pendingPluginDecisionsForHome {
    if (_plugins.status != PluginsModuleStatus.ready ||
        readOnly ||
        !_plugins.downloadFilter.isActive ||
        _plugins.pendingFilterDecisions.isEmpty) {
      return const [];
    }
    final online =
        onlineState(this) == true || _plugins.lastSyncOutcome != null;
    return online ? _plugins.pendingFilterDecisions : const [];
  }

  /// הכניסה לחנות: התוספים החדשים נרשמים כמוזכרים, פעם אחת במחשב.
  Future<void> markPluginsVisited() async {
    final fresh = newPluginsForHome;
    if (fresh.isEmpty || _markingPluginsVisited) return;
    _markingPluginsVisited = true;
    try {
      await _plugins.markHomeNotified(fresh);
    } finally {
      _markingPluginsVisited = false;
    }
    if (isActive) notifyListeners();
  }

  Future<void> _loadReportsIntro() async {
    final seen = await _notices.hasSeen(NoticesSeenStore.errorReportsIntro);
    if (!seen && isActive) _update(() => _reportsIntroPending = true);
  }

  /// נקרא פעם אחת (בעלייה, או בלחיצה הראשונה כשהעלייה לא רצה).
  Future<void> loadSemanticConsentAnswer() => _semanticAnswerLoad ??= () async {
        final answered =
            await _notices.hasSeen(NoticesSeenStore.semanticConsentAnswered);
        if (isActive) {
          _update(() => _semanticConsentAnswered ??= answered);
        }
      }();

  /// הסכמה חסרה שעוד לא נענתה בחלון שלפני העדכון — אחרי תשובה הבית שקט,
  /// וההפעלה נשארת בהגדרות ובדף הספרייה.
  bool get semanticConsentUnanswered =>
      _library.semanticConsentRequired && _semanticConsentAnswered == false;

  Future<void> _recordSemanticConsentAnswer() async {
    await loadSemanticConsentAnswer();
    _update(() => _semanticConsentAnswered = true);
    await _notices.markSeen(NoticesSeenStore.semanticConsentAnswered);
  }

  /// "הבנתי" בהודעה — נרשם רק עכשיו, ולא כשהיא הופיעה.
  Future<void> dismissReportsIntro() async {
    if (!_reportsIntroPending) return;
    _update(() => _reportsIntroPending = false);
    await _notices.markSeen(NoticesSeenStore.errorReportsIntro);
  }

  /// סופר מה ממתין באוצריא לאיסוף. אם הספירה אינה זמינה נשאר המספר הקודם.
  Future<void> recountReportsToCollect() async {
    if (reportsBlocked || !isActive) return;
    final revision = ++_reportCountRevision;
    final counted =
        await _errorReports.countWaiting(otzariaRunning: _otzariaIsRunning);
    final legacy = _errorReports.unmigratedLegacy.isNotEmpty &&
        !await _notices.hasSeen(NoticesSeenStore.legacyReportsNotice);
    if (!isActive || revision != _reportCountRevision) return;
    _update(() {
      if (counted != null) _errorReportsToCollect = counted;
      _legacyReportsNotice = legacy;
    });
  }

  Future<void> dismissLegacyReportsNotice() async {
    if (!_legacyReportsNotice) return;
    _update(() => _legacyReportsNotice = false);
    await _notices.markSeen(NoticesSeenStore.legacyReportsNotice);
  }

  void _markChecked() {
    if (isActive) _update(() => _checkedAt = DateTime.now());
  }

  /// מצב המודולים לאבחון הדיווח — בלי נתיבים ושמות קבצים של המשתמש.
  Map<String, dynamic> _reportState() {
    final s = settings.settings;
    return {
      'readOnly': readOnly,
      'mirrorLocked': mirrorLocked,
      'otzaria': _otzaria.status.name,
      'otzariaVersion': _otzaria.currentVersion,
      'otzariaRunning': _otzariaIsRunning,
      'library': _library.status.name,
      'plugins': _plugins.status.name,
      'pluginDetails': _plugins.diagnostics,
      'customApps': _customApps.hasApps,
      'launcherUpdateReady': _launcherUpdate.hasUpdateReady,
      'autoCheckUpdates': s.autoCheckUpdates,
      'autoInstall': s.autoInstall,
      'personalUpdateMode': s.personalUpdateMode,
      'crashReportMode': s.crashReportMode.wireName,
      'language': s.language.name,
    };
  }

  Future<void> _startReports(AppReportsController reports) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!isActive) return;
    reports.startBackground();
    final outcome = await reports.runCrashCheck(
      showPrompt: (candidate) async {
        final shown = await prompts.showCrashPrompt(reports, candidate);
        return shown ?? false;
      },
    );
    if (outcome == CrashReportOutcome.sentAutomatically && isActive) {
      UiSnack.show(AppL10n.strings.appReports.crashAutoSentSnack);
    }
  }

  /// המחשב הזה נרשם בהרצה הזו בלי לחיצה על "רישום" — הערה שקטה בבית.
  bool get preparedForThisMachine => _preparedHere;
  bool _preparedHere = false;

  /// הבדיקות של העלייה: המקומית (הבית כבר במצבו, גם מסך הפתיחה), והמקוונת —
  /// שקובעת אם זה המחשב המחובר.
  final Completer<void> _startupLocal = Completer<void>();
  Future<void> _startupOnline = Future<void>.value();

  /// הבדיקה המקוונת של העלייה הסתיימה (או לא רצה כלל) — עד אז `null` אינו
  /// "לא ידוע", אלא "עוד לא".
  bool _startupOnlineDone = true;

  /// השאלה נשאלת פעם אחת לכונן (ההגדרה נוסעת איתו). כונן מוגן אינו יכול
  /// לשמור תשובה, ובמצב נעול אסור לשנות הגדרות — בשניהם לא שואלים.
  bool get shouldAskPersonalScope =>
      !readOnly && !settings.settings.personalModeAsked && !saferMode.isLocked;

  /// אחרי שאלת הקריסה ואחרי שהבית התייצב (מסך הפתיחה כבר מוצג), באותו תור
  /// דיאלוגים. סגירה בלי תשובה אינה נשמרת, ולכן השאלה חוזרת בהפעלה הבאה.
  Future<void> _askPersonalScopeAfter(Future<void> crashCheck) async {
    try {
      await crashCheck;
    } catch (_) {}
    await _firstFrame.future;
    await _startupLocal.future;
    if (!isActive || !shouldAskPersonalScope) return;
    final answer = await prompts.runDialog(prompts.askPersonalScope);
    if (answer == null || !isActive || !shouldAskPersonalScope) return;
    await choosePersonalScope(
      personal: answer.personal,
      fromQuestion: true,
      showAndroid: answer.showAndroid,
    );
  }

  /// בדיקה ברשת רצה ונכשלה. בלי בדיקה (`null`) לא ידוע — ולא רושמים.
  bool get _provenOffline => onlineState(this) == false;

  /// התשובה לשאלה וגם הבחירה בהגדרות. "רק המחשב שלי" רושם מיד רק מחשב שהוכח
  /// לא מחובר ואוצריא מותקנת בו; אחרת נדלק הדגל לרישום במחשב כזה.
  Future<void> choosePersonalScope({
    required bool personal,
    bool fromQuestion = false,
    bool? showAndroid,
  }) async {
    // בהגדרות האזהרה כבר נשאלה לפני הבחירה.
    if (personal && fromQuestion && await _library.mirrorHoldsFullDb()) {
      final approved = await prompts.runDialog(prompts.confirmPersonalMode);
      if (approved != true || !isActive) return;
    }
    await _startupOnline;
    if (!isActive) return;
    var registered = false;
    if (personal && !readOnly && _provenOffline) {
      if (_otzaria.currentVersion == null) await _otzaria.ensureChecked();
      if (!isActive) return;
      registered = _otzaria.currentVersion != null &&
          await _library.capturePersonalVersion();
    }
    if (!isActive) return;
    final pending =
        personal && !registered && await _library.hasNoRegisteredMachine();
    await settings.update(
      settings.settings.copyWith(
        personalUpdateMode: personal,
        personalModeAsked: true,
        showAndroid: showAndroid,
        personalAutoRegisterPending: pending,
      ),
    );
    if (registered && isActive) _update(() => _preparedHere = true);
  }

  /// אירוע של העלייה, לא של הבדיקה (§5.4): לפי הדגל שבכונן, פעם אחת, נרשם
  /// המחשב הראשון שאוצריא מותקנת בו ושהבדיקה ברשת בו נכשלה.
  @visibleForTesting
  Future<void> registerPendingMachine() async {
    final s = settings.settings;
    if (!isActive || readOnly) return;
    if (!s.personalUpdateMode || !s.personalAutoRegisterPending) return;
    if (!_provenOffline || _otzaria.currentVersion == null) return;
    if (!await _library.hasNoRegisteredMachine()) {
      await _clearAutoRegister();
      return;
    }
    if (!await _library.capturePersonalVersion() || !isActive) return;
    await _clearAutoRegister();
    _update(() => _preparedHere = true);
  }

  Future<void> _clearAutoRegister() async {
    if (!isActive || !settings.settings.personalAutoRegisterPending) return;
    await settings.update(
      settings.settings.copyWith(personalAutoRegisterPending: false),
    );
  }

  /// הבית מסביר שהבחירה ממתינה למחשב שאוצריא מותקנת בו.
  bool get personalRegistrationPending =>
      settings.settings.personalUpdateMode &&
      settings.settings.personalAutoRegisterPending &&
      _library.registeredMachines.isEmpty;

  /// כאן אוצריא מותקנת ולא ידוע אם המחשב מחובר (לא רצה בדיקה ברשת): רישום
  /// אוטומטי לא יקרה, ולכן הבית מציע את הכפתור במקום הבטחה.
  bool get personalPendingNeedsClick =>
      personalRegistrationPending &&
      !readOnly &&
      _startupOnlineDone &&
      !isCheckingOnline &&
      onlineState(this) == null &&
      _otzaria.currentVersion != null;

  /// "הסרה" בהגדרות. גם מבטלת רישום אוטומטי שממתין — כדי שהסרת המחשב
  /// האחרון לא תרשום מחשב מחדש בהפעלה הבאה.
  Future<void> forgetRegisteredMachine(String machineKey) async {
    await _clearAutoRegister();
    await _library.forgetMachine(machineKey);
  }

  /// "הוספת מחשב ידנית" בהגדרות. הרישום האוטומטי שממתין כבר לא נחוץ: יש מחשב
  /// שקובע מאיזו גרסה מורידים.
  Future<void> registerMachineManually(String name, int version) async {
    await _library.registerMachineManually(name, version);
    await afterManualRegistration();
  }

  /// אחרי "רישום המחשב הזה" (לחיצה מפורשת): הרישום האוטומטי כבר לא נחוץ.
  Future<void> afterManualRegistration() async {
    if (!await _library.hasNoRegisteredMachine()) await _clearAutoRegister();
  }

  bool get _needsElevation =>
      _library.needsElevation ||
      _otzaria.needsElevation ||
      _launcherUpdate.needsElevation;

  /// [restartElevated] יפעל עכשיו: רק ב-Windows, כשיש כשל הרשאות, ולא
  /// בזמן פעולה שיציאה קוטעת.
  bool get canRestartElevated =>
      Platform.isWindows &&
      _needsElevation &&
      !_elevationPending &&
      !exitWouldInterrupt;

  /// הפס "הפעלה מחדש כמנהל" בבית. "לא עכשיו" מסתיר אותו עד סוף ההרצה.
  bool get offersElevation => canRestartElevated && !_elevationDismissed;

  void dismissElevation() => _update(() => _elevationDismissed = true);

  Future<void> restartElevated() async {
    if (!Platform.isWindows || !_needsElevation || _elevationPending) return;
    final t = AppL10n.strings.elevation;
    await _searchFeedback.stopAndWait();
    if (!isActive) return;
    if (exitWouldInterrupt) {
      UiSnack.show(t.busyNotice);
      return;
    }

    _update(() => _elevationPending = true);
    final Object? failure;
    try {
      failure = await Elevation.restartElevated();
    } finally {
      if (isActive) {
        _update(() => _elevationPending = false);
        _offers.resume();
      }
    }
    if (failure != null && failure != Elevation.cancelled) {
      UiSnack.showError(t.restartFailedSnack('$failure'));
    }
  }

  void _syncRunningPoll() {
    if (_otzariaIsRunning) _runningWatch ??= _watchUntilClosed();
  }

  Future<void> _watchUntilClosed() async {
    try {
      while (isActive && _otzariaIsRunning) {
        final exited = await runningLocator.waitForExit(_runningWatchSlice);
        if (!isActive) return;
        if (exited == null) {
          final elapsed = Completer<void>();
          _runningPoll = Timer(_runningPollInterval, elapsed.complete);
          await elapsed.future;
          if (!isActive) return;
        }
        await _otzaria.refreshRunningState();
      }
    } finally {
      _runningWatch = null;
    }
  }

  /// הצבת ערך idempotent — ה-setter מתעלם מאותו ערך, ולכן אין בדיקה חוזרת.
  void _applySettings(AppSettings s) {
    // נקרא בכל שינוי בסשן; רק הגדרות חדשות מבטלות את "אין חדש".
    if (_appliedSettings != null && !identical(s, _appliedSettings)) {
      _foundNothing = null;
    }
    _appliedSettings = s;
    if (s.personalUpdateMode && !_library.personalUpdateMode) {
      _library.personalUpdateMode = true;
      unawaited(_library.refreshRegisteredMachines());
    } else {
      _library.personalUpdateMode = s.personalUpdateMode;
    }
    _library.semanticPreference = s.semanticDownload;
  }

  /// בדיקת תהליך טרייה מיד לפני פעולה שאוצריא הפתוחה חוסמת. `force`: אינה
  /// מסתפקת בתשובה של בדיקה שכבר הייתה באוויר.
  Future<bool> refreshProcessState() =>
      _otzaria.refreshRunningState(force: true);

  Future<bool> closeOtzaria() => _offers.holdFor(() async {
        if (_library.isOtzariaUpdating) return false;
        final closed = await _otzaria.closeRunning();
        if (isActive) _syncRunningPoll();
        return closed;
      });

  bool _blockedByReadOnly() {
    if (!readOnly) return false;
    final t = AppL10n.strings.readOnlyDrive;
    UiSnack.show(
      mirrorLocked
          ? t.downloadsDisabledSnackMirrorLocked
          : driveFull
              ? t.downloadsDisabledSnackDriveFull
              : t.downloadsDisabledSnack,
    );
    return true;
  }

  Future<void> checkAll() async {
    await _launcherFlow.checkMirror();
    if (!isActive) return;

    await _otzaria.checkForUpdate();
    if (!isActive) return;
    unawaited(_plugins.refreshInstalled());

    await _library.reconcileOtzariaHandoff();
    if (!isActive) return;
    await _library.checkForUpdate();
    if (!isActive) return;
    await _autoInstallIfEnabled();
    if (!isActive) return;
    _markChecked();
    _requestFeedbackSync();
    await _offers.request();
  }

  Future<bool> _prepareOffer() async {
    await WidgetsBinding.instance.endOfFrame;
    await _errorReportsIntro;
    return isActive && _otzaria.launchPath != null;
  }

  Future<Duration?> _syncSearchFeedback() async {
    await _firstFrame.future;
    if (!isActive) return null;
    if (exitPending) return SearchFeedbackController.minRetry;
    return _searchFeedback.synchronize();
  }

  void _requestFeedbackSync() {
    if (!reportsBlocked && isActive) unawaited(_feedbackSync.request());
  }

  Future<void> grantSemanticConsent() async {
    if (await refreshProcessState()) {
      UiSnack.showError(AppL10n.strings.home.otzariaOpenSnack);
      return;
    }
    if (!isActive) return;
    final agreed = await prompts.confirmSemanticConsent();
    if (!agreed || !isActive) return;
    await _writeSemanticConsent();
  }

  /// מחזיר מה לומר כשלא נכתבה ([snack] — גם כהודעה צפה). מפתח שהשרת חסם
  /// אינו נפתח בהסכמה חדשה, ולכן גם הוא תשובה: לא שואלים עליו שוב.
  Future<String?> _writeSemanticConsent({bool snack = true}) async {
    final t = AppL10n.strings.libraryDomain;
    String? problem;
    try {
      switch (await _searchFeedback.grantConsent()) {
        case ConsentWrite.failed:
          problem = t.semanticConsentNotSaved;
        case ConsentWrite.blocked:
          problem = t.semanticConsentBlocked;
          await _recordSemanticConsentAnswer();
        case ConsentWrite.granted:
          _requestFeedbackSync();
          await _recordSemanticConsentAnswer();
          await _library.checkForUpdate(fresh: true);
      }
    } catch (error, stack) {
      AppLogger.instance.error('כתיבת ההסכמה לחיפוש החכם נכשלה', error, stack);
      problem = t.semanticConsentNotSaved;
    }
    if (problem != null && snack) UiSnack.showError(problem);
    return problem;
  }

  Future<void> uploadReports({bool confirmLargeBatch = true}) =>
      _offers.guardedUpload(
        blocked: () => _blockedByReadOnly() || !isActive || _closing,
        run: (onActive) {
          _reportsStopRequested = false;
          return prompts.uploadReports(
            confirmLargeBatch: confirmLargeBatch,
            isCancelled: () => _reportsStopRequested || !isActive || _closing,
            onActiveChanged: onActive,
            onUploadingChanged: (uploading) {
              if (!isActive) return;
              _update(() => _uploadingReports = uploading);
              _syncSleepInhibition();
              _offers.resume();
            },
          );
        },
      );

  void stopReports() {
    _reportsStopRequested = true;
    _errorReports.stop();
    if (_synchronizingAll) {
      _update(() => _synchronizationCancelled = true);
    }
  }

  bool _synchronizingAll = false;
  bool _synchronizationCancelled = false;
  VoidCallback? _wakeSynchronization;

  bool get synchronizingAll => _synchronizingAll;
  bool get synchronizationCancelling =>
      _synchronizingAll && _synchronizationCancelled;
  bool get canCancelSynchronization =>
      _synchronizingAll && !_synchronizationCancelled && !exitPending;

  bool get canSynchronizeAll =>
      isActive &&
      !_closing &&
      !readOnly &&
      !_provenOffline &&
      !shouldAskPersonalScope &&
      !_synchronizingAll &&
      !updatingLauncherFirst &&
      !isCheckingNow &&
      !exitWouldInterrupt &&
      !_offers.busy &&
      !tasks.anyRunning &&
      !_downloads.isPreparing;

  /// The Home disclosure makes this one explicit request for selected downloads
  /// and the existing outbox. It does not collect reports or change preferences.
  Future<void> synchronizeAll() async {
    if (!canSynchronizeAll) return;
    await _withSynchronization(
      () => launcherFirst(AfterLauncherUpdate.synchronizeAll),
    );
  }

  Future<void> _withSynchronization(Future<void> Function() action) async {
    _update(() {
      _synchronizingAll = true;
      _synchronizationCancelled = false;
    });
    try {
      await _offers.holdFor(action);
    } finally {
      if (isActive) {
        _update(() => _synchronizingAll = false);
        _syncSleepInhibition();
      }
    }
  }

  Future<void> _continueSynchronization() async {
    if (!_synchronizingAll) {
      while (!canSynchronizeAll) {
        if (!await _waitForSynchronization(() => canSynchronizeAll)) return;
      }
      await _withSynchronization(_synchronizeDownloadsAndReports);
    } else {
      await _synchronizeDownloadsAndReports();
    }
  }

  Future<bool> _waitForSynchronization(bool Function() ready) async {
    bool stopped() =>
        !isActive || _closing || readOnly || _synchronizationCancelled;
    if (stopped()) return false;
    final changed = Completer<void>();
    void wake() {
      if (!changed.isCompleted && (stopped() || ready())) changed.complete();
    }

    final signals = Listenable.merge([this, _errorReports, tasks]);
    signals.addListener(wake);
    _wakeSynchronization = wake;
    try {
      wake();
      await changed.future;
      return !stopped();
    } finally {
      signals.removeListener(wake);
      _wakeSynchronization = null;
    }
  }

  Future<void> _synchronizeDownloadsAndReports() async {
    if (!isActive || _closing || _synchronizationCancelled || readOnly) return;
    if (settings.settings.hasSyncSelection) {
      await downloadAll(forceSemantic: true);
    }
    if (!isActive || _closing || _synchronizationCancelled || reportsBlocked) {
      return;
    }
    bool reportsReady() =>
        !_errorReports.isUploading &&
        !_errorReports.isCollecting &&
        !_offers.uploadActive;
    while (!reportsReady()) {
      if (!await _waitForSynchronization(reportsReady)) return;
    }
    await uploadReports(confirmLargeBatch: false);
  }

  /// Explicit cancellation needs no second confirmation. Existing download
  /// rollback and uploader cancellation still own the actual I/O cleanup.
  Future<void> cancelSynchronization() async {
    if (!isActive || !canCancelSynchronization) return;
    _update(() => _synchronizationCancelled = true);
    stopReports();
    abandonPreparingDownload();
    try {
      await Future.wait([
        _downloads.cancelAndWait(),
        _launcherUpdate.cancelAndWait(),
      ]);
    } finally {
      await _afterLauncherUpdate.clear();
    }
  }

  Future<void> checkOnline() async {
    if (readOnly || _isCheckingOnline) return;
    _update(() {
      _isCheckingOnline = true;
      _foundNothing = null;
    });
    await _launcherFlow.checkMirror();
    if (!isActive) return;
    await Future.wait([
      _otzaria.checkOnline(),
      _library.checkOnline(),
      _plugins.checkOnline(),
      _launcherUpdate.checkOnline(),
    ]);
    if (!isActive) return;
    _update(() => _isCheckingOnline = false);
    _markChecked();
    unawaited(_measureDriveFree());
  }

  /// "הורדה והפעלה מחדש" בדף הכלי: מה חדש כבר מוצג בדף, ולכן אישור
  /// ההתקנה שאחרי ההורדה אינו חוזר עליו.
  Future<void> downloadLauncherUpdate() =>
      _fromLauncherPage(_launcherFlow.download);

  /// עבודה פעילה כלשהי — ליציאה, לשינה ולהחלפת קובץ ההרצה, **לא** כהרשאה
  /// לפעולה אחרת: לזה משמשים הגטרים שלפי משאב שאחריו.
  bool get longTaskRunning => _downloads.isDownloading || _otherLongTask;

  bool get _otherLongTask =>
      _otherLongTaskBesidesDelivery ||
      _plugins.isUpdatingAll ||
      _defender.isApplying ||
      _defender.isScanning ||
      _defender.isStartingService ||
      _defender.isRemoving;

  /// בלי מסירת התוספים לאוצריא: שם העבודה בתהליך אחר והמשגר רק ממתין, ולכן
  /// אין סיבה להוריד את עדיפות הממשק שלו.
  bool get _otherLongTaskBesidesDelivery =>
      _android.isBusy ||
      _installingHereBesidesDelivery ||
      _customApps.isLearning ||
      _customApps.isDownloadingAll ||
      _plugins.isExporting ||
      _plugins.isApplyingFilter ||
      // הסנכרון שבתוך ההורדה הוא ההורדה עצמה, לא משימה נוספת.
      (_plugins.isSyncing &&
          !_downloads.pendingComponents.contains(MirrorComponent.plugins)) ||
      exitPending;

  /// התקנה במחשב הזה רצה — אוצריא נסגרת, מוחלפת או נפתחת באמצעה.
  bool get _installingHere =>
      _installingHereBesidesDelivery || _plugins.isUpdatingAll;

  bool get _installingHereBesidesDelivery =>
      _library.isApplying ||
      _library.status == LibraryModuleStatus.updating ||
      _otzaria.status == OtzariaModuleStatus.installing ||
      _customApps.isBusy;

  /// אזורי המראה שההורדה עוד עשויה לכתוב. לפני שהתוכנית ידועה ובזמן
  /// הניקוי — כולם.
  Set<MirrorComponent> get mirrorBeingWritten => (_downloads.isPreparing &&
              !_downloads.isDownloading &&
              !_downloads.isAbandoned) ||
          _downloads.pendingSweep != null
      ? MirrorComponent.values.toSet()
      : _downloads.pendingComponents;

  /// שלבי "עדכון כאן" שקוראים מראה שעוד נכתבת; הם ממתינים לסוף הכתיבה.
  Set<GuidanceItem> get installsBlockedByDownload => {
        for (final component in mirrorBeingWritten)
          if (switch (component) {
            MirrorComponent.app => GuidanceItem.app,
            MirrorComponent.library => GuidanceItem.library,
            MirrorComponent.plugins => GuidanceItem.plugins,
            // החבילה נכתבת רק למראה שלה; שום שלב של "עדכון כאן" אינו קורא אותה.
            MirrorComponent.defender => null,
          }
              case final item?)
            item,
        // מסירה נדחית גם בזמן העתקת החנות (`deliver`), ולכן השלב ממתין.
        if (_plugins.isSyncing ||
            _plugins.isExporting ||
            _plugins.isApplyingFilter ||
            // רצף מסירות שממשיך ברקע — שלב שני היה שולח אותם שוב.
            _plugins.isDeliveryRunActive)
          GuidanceItem.plugins,
      };

  /// מה הבית מציע להתקין כאן בזמן הורדה שרצה ברקע — רק כשהיא המשימה היחידה.
  Set<GuidanceItem>? get hereDuringDownload =>
      _downloads.isDownloading && tasks.downloadHidden && !_otherLongTask
          ? GuidanceItem.values.toSet().difference(installsBlockedByDownload)
          : null;

  /// התקנה, שמירה וייצוא בחנות: קוראות את מראה התוספים ומוסרות לאוצריא.
  bool get pluginActionsBlockedElsewhere =>
      installsBlockedByDownload.contains(GuidanceItem.plugins) ||
      _library.isApplying ||
      _library.isOtzariaUpdating ||
      _library.status == LibraryModuleStatus.updating ||
      _otzaria.status == OtzariaModuleStatus.installing ||
      _customApps.isBusy;

  /// "רענון" בחנות כותב את מראה התוספים ובוחר גרסאות לפי המתקין שבכונן —
  /// ולכן גם מתקין שעוד יורד חוסם אותו.
  bool get pluginSyncBlockedElsewhere =>
      mirrorBeingWritten.contains(MirrorComponent.plugins) ||
      mirrorBeingWritten.contains(MirrorComponent.app) ||
      _updateHereReads(GuidanceItem.plugins);

  bool _updateHereReads(GuidanceItem stage) => switch (tasks.updateTask) {
        final UpdateHereTask task when !task.isFinished =>
          task.stages.indexOf(stage) >= task.stageIndex,
        _ => false,
      };

  /// התקנת אוצריא וההחלה של הספרייה — רק אחרי שהמראה שלהן נכתבה.
  bool get appInstallBlocked =>
      _installingHere ||
      _library.isOtzariaUpdating ||
      exitPending ||
      installsBlockedByDownload.contains(GuidanceItem.app);
  bool get libraryApplyBlocked =>
      _installingHere ||
      _library.isOtzariaUpdating ||
      exitPending ||
      installsBlockedByDownload.contains(GuidanceItem.library);

  /// איסוף כותב לתור של אוצריא, ולכן לא בזמן התקנה כאן; ההורדות אינן נוגעות בו.
  bool get reportsCollectBlocked =>
      _installingHere || tasks.updateInProgress || exitPending;

  /// שליחה קוראת רק את תיבת היוצאים — כפילות נחסמת ב-`guardedUpload`.
  bool get reportsUploadBlocked => exitPending;

  /// "הורדה" לא מתחילה: יציאה ממתינה, "עדכון כאן" קורא את המראה, או התקנה
  /// כאן שמראה שלה הייתה מתחלפת. תוספים — לפי התוכנית, ב-[blocksComponent].
  bool get downloadBlocked =>
      exitPending ||
      tasks.updateInProgress ||
      _library.isApplying ||
      _library.isOtzariaUpdating ||
      _library.status == LibraryModuleStatus.updating ||
      _otzaria.status == OtzariaModuleStatus.installing;

  /// הבית מציע הורדה בשביל Defender גם כשכל השאר מעודכן — אך רק כשההורדה
  /// עצמה יכולה לרוץ (`hasSyncSelection`).
  bool get defenderDownloadDue =>
      settings.settings.hasSyncSelection && _defender.isDue(settings.settings);

  bool get exitPending => _elevationPending || _launcherUpdate.isInstalling;

  void _setBackground(bool heavy) {
    if (heavy && _releaseBackground == null) {
      _releaseBackground = _backgroundPriority.acquire();
    } else if (!heavy && _releaseBackground != null) {
      _releaseBackground!();
      _releaseBackground = null;
    }
  }

  void _syncSleepInhibition() {
    // חיפוש חכם, דוחות ומסירת תוספים לאוצריא קלים. עדיפות נמוכה בזמן שאוצריא
    // מתקינה מרעיבה את הממשק: עצירות של 4–5 שניות (#349, #385).
    _setBackground(
      _downloads.isDownloading ||
          _otherLongTaskBesidesDelivery ||
          _launcherUpdate.isDownloading ||
          _library.downloadStatus == MirrorDownloadStatus.downloading ||
          _otzaria.downloadStatus == OtzariaDownloadStatus.downloading,
    );
    _syncSleep();
  }

  void _syncSleep() => _sleepInhibitor.setActive(
        exitWouldInterrupt ||
            _searchFeedback.isCollecting ||
            _searchFeedback.isUploading ||
            _launcherUpdate.isDownloading ||
            _library.downloadStatus == MirrorDownloadStatus.downloading ||
            _otzaria.downloadStatus == OtzariaDownloadStatus.downloading ||
            _plugins.isInInstallWindow,
      );

  bool get exitWouldInterrupt =>
      longTaskRunning ||
      // מראה נפרדת שרצה לצד הורדת המראה ועשויה להימשך אחריה.
      _launcherUpdate.isDownloading ||
      // מסירות של "עדכון כאן" שהסתיים מוקדם; כמו "עדכון הכול".
      _plugins.isDeliveryRunActive ||
      _errorReports.isCollecting ||
      _errorReports.isUploading ||
      _uploadingReports;

  Future<void> installLauncherUpdate() =>
      _fromLauncherPage(_launcherFlow.install);

  final AfterLauncherUpdateStore? _injectedAfterLauncherUpdate;
  late final AfterLauncherUpdateStore _afterLauncherUpdate =
      _injectedAfterLauncherUpdate ?? AfterLauncherUpdateStore(stateFilesDir);

  /// הכפתור הראשי של הבית מעדכן את הכלי לפני השאר.
  bool get updatingLauncherFirst => _launcherFirstThen != null;
  AfterLauncherUpdate? _launcherFirstThen;

  /// הכפתור הראשי של הבית: גרסה חדשה של הכלי מותקנת קודם, ו-[then] ממשיך
  /// בהפעלה החדשה — או מיד, כשהכלי לא הופעל מחדש (ביטול, כשל, macOS).
  Future<void> launcherFirst(AfterLauncherUpdate then) async {
    if (_launcherFirstThen != null || !isActive) return;
    if (then == AfterLauncherUpdate.synchronizeAll && !_synchronizingAll) {
      return;
    }
    final c = _launcherUpdate;
    // בדיקה שנכשלה בעלייה או ישנה אינה הוכחה שאין גרסה חדשה — כמו בשאר הרכיבים.
    if ((then == AfterLauncherUpdate.download ||
            then == AfterLauncherUpdate.synchronizeAll) &&
        !readOnly &&
        !c.isDownloading &&
        !(c.hasUpdateReady && c.canInstall) &&
        OnlineCheckStamp(
          checkedAt: c.onlineCheckedAt,
          error: c.onlineCheckError,
        ).needsRefresh()) {
      _update(() => _launcherFirstThen = then);
      try {
        await c.checkOnline();
      } finally {
        if (isActive) _update(() => _launcherFirstThen = null);
      }
      if (!isActive || _closing) return;
    }
    final Future<void> Function()? update = readOnly || c.isDownloading
        ? null
        : c.hasUpdateReady && c.canInstall
            ? _launcherFlow.install
            : c.hasOnlineUpdate
                ? _launcherFlow.download
                : null;
    if (update != null) {
      _update(() => _launcherFirstThen = then);
      try {
        await update();
      } catch (e, st) {
        AppLogger.instance.error('עדכון הכלי שלפני השאר נכשל', e, st);
      } finally {
        if (isActive) _update(() => _launcherFirstThen = null);
      }
      // הוחלף והופעל מחדש — התהליך הזה נסגר, והגרסה החדשה ממשיכה.
      if (c.isInstalling || !isActive || _closing) return;
      await _afterLauncherUpdate.clear();
    }
    await _runAfterLauncherUpdate(then);
  }

  Future<void> _runAfterLauncherUpdate(AfterLauncherUpdate then) async {
    if (!isActive || _closing) return;
    switch (then) {
      case AfterLauncherUpdate.download:
        await downloadAll();
      case AfterLauncherUpdate.updateHere:
        final items =
            deriveHomeGuidance(guidanceFactsFromSession(this)).hereItems;
        if (items.isNotEmpty) await updateHere(items);
      case AfterLauncherUpdate.synchronizeAll:
        await _continueSynchronization();
    }
  }

  /// הגרסה החדשה ממשיכה במה שהכפתור הראשי התחיל לפני ההחלפה — אחרי הבדיקות
  /// ושאלת העלייה, שההורדה תלויה בתשובה שלה.
  Future<void> _resumeAfterLauncherUpdate(Future<void> scopeQuestion) async {
    final then = await _afterLauncherUpdate.take();
    if (then == null) return;
    try {
      await scopeQuestion;
    } catch (_) {}
    await _startupLocal.future;
    await _startupOnline;
    if (!isActive || _closing) return;
    // בלי בדיקה בעלייה הספרייה והתוספים עוד לא ידועים, והרשימה הייתה מדלגת עליהם.
    if (then == AfterLauncherUpdate.updateHere) {
      await _library.checkForUpdate();
      if (!isActive || _closing) return;
      await _plugins.refreshInstalled();
    }
    await _runAfterLauncherUpdate(then);
  }

  Future<void> _fromLauncherPage(Future<void> Function() action) async {
    if (!isActive) return;
    _whatsNewAlreadyShown = true;
    try {
      await action();
    } finally {
      _whatsNewAlreadyShown = false;
    }
  }

  /// מ-[launcherFirst] הסימון נשמר רק אחרי האישור, כדי שהגיל שלו יימדד מההחלפה;
  /// סימון שלא נשמר נחשב סירוב — אחרת ההמשך היה הולך לאיבוד בהפעלה מחדש.
  Future<bool> _confirmLauncherInstall(String version) async {
    final then = _launcherFirstThen;
    final combined = then == AfterLauncherUpdate.synchronizeAll;
    // This action's visible disclosure includes updating and restarting the tool.
    // The install flow still rechecks active work before replacing it.
    final approved = combined
        ? _synchronizingAll &&
            !_synchronizationCancelled &&
            isActive &&
            !_closing
        : await prompts.confirmLauncherInstall(
            version,
            whatsNew: _whatsNewAlreadyShown
                ? null
                : _launcherUpdate.downloadedWhatsNew,
          );
    if (!approved || then == null) return approved;
    final saved = await _afterLauncherUpdate.save(then);
    if (combined && (_synchronizationCancelled || !isActive || _closing)) {
      await _afterLauncherUpdate.clear();
      return false;
    }
    return saved;
  }

  Future<void> _autoInstallIfEnabled() async {
    final skippedWhileRunning = await _autoInstall.run(
      enabled: settings.settings.autoInstall,
    );
    if (isActive) _update(() => _autoInstallSkipped = skippedWhileRunning);
  }

  @visibleForTesting
  Map<MirrorComponent, List<String>> get downloadMirrorDirs => {
        MirrorComponent.app: [_otzaria.mirrorDir],
        MirrorComponent.library: [
          _library.mirrorDir,
          _library.companionsMirrorDir,
          _library.semanticMirrorDir,
          _library.keyedVectorsMirrorDir,
        ],
        MirrorComponent.plugins: _plugins.mirrorDirs,
        MirrorComponent.defender: _defender.mirrorDirs,
      };

  Future<void> cancelDownload() async {
    if (!_downloads.isDownloading || _downloads.isCancelling || !isActive) {
      return;
    }
    final approved = await prompts.confirmCancelDownload();
    if (!approved || !isActive || !_downloads.isDownloading) return;
    if (_synchronizingAll) {
      _update(() => _synchronizationCancelled = true);
    }
    _downloads.requestCancel();
  }

  /// [LauncherCrashSession.closeGuard]: שואל רק בזמן פעולה ארוכה, ועוצר
  /// הורדה תוך שמירת ההתקדמות לפני שהחלון נסגר.
  Future<bool> confirmClose() async {
    final watch = Stopwatch()..start();
    int lapMs() {
      final ms = watch.elapsedMilliseconds;
      watch.reset();
      return ms;
    }

    // הסגירה מסתיימת ב-`exit`, ושום dispose לא ירוץ אחריה.
    await _faq.flush().timeout(const Duration(seconds: 1), onTimeout: () {});
    final faqMs = lapMs();
    // גם במסירת התוספים, שאינה longTask; בשאלות (סגירת אוצריא, משתמש אחר) עוד לא רץ דבר.
    // וגם מסירות שממשיכות ברקע אחרי "סיום בלי לחכות".
    final updatingHere = _plugins.isDeliveryRunActive ||
        switch (tasks.updateTask) {
          // אוצריא מעדכנת בעצמה; סגירת הכלי אינה קוטעת דבר.
          UpdateHereTask(libraryByOtzaria: true) => false,
          UpdateHereTask(phase: UpdateHereTaskPhase.running) => true,
          _ => false,
        };
    final launcherDownloading = _launcherUpdate.isDownloading;
    if (!isActive) return true;
    if (!(longTaskRunning || updatingHere || launcherDownloading)) {
      // מסירה בודדת מהחנות: קצרה, בלי שאלה — רק לא לקטוע אותה באמצע.
      return _closeApproved(await _stopDeliveries());
    }
    final downloading = _downloads.isDownloading ||
        launcherDownloading ||
        _android.isDownloading;
    if (_closingDownload) return false;
    final approved = await prompts.confirmClose(downloading: downloading);
    if (!approved) return false;
    if (!isActive) return true;
    lapMs();
    if (downloading) _update(() => _closingDownload = true);
    // המסירות קודם: "חזרה לכלי" מהן משאירה את ההורדות רצות כרגיל.
    if (!await _stopDeliveries()) {
      if (_closingDownload) _update(() => _closingDownload = false);
      return false;
    }
    final deliveriesMs = lapMs();
    try {
      await _closeApproved(true);
      await Future.wait([
        _downloads.cancelAndWait(keepProgress: true),
        _launcherUpdate.cancelAndWait(),
        _android.cancelAndWait(),
      ]);
    } catch (_) {
      // שומר הסגירה בולע את השגיאה וסוגר; השכבה לא תישאר אם הוא ישתנה.
      if (_closingDownload) _update(() => _closingDownload = false);
      rethrow;
    }
    if (downloading) {
      AppLogger.maybeInstance?.info(
        'סגירה בזמן הורדה: שטיפת שאלות נפוצות ${faqMs}ms, '
        'עצירת מסירות ${deliveriesMs}ms, עצירת ההורדה ${lapMs()}ms',
      );
    }
    return true;
  }

  /// נסגר באמצע הורדה: החלון מראה שהכתיבה נעצרת, ולא נראה תקוע.
  bool get closingDownload => _closingDownload;
  bool _closingDownload = false;
  @visibleForTesting
  void showClosingForTest() => _update(() => _closingDownload = true);

  /// החלון נסגר: [launcherFirst] אינו ממשיך לפעולה שתיקטע ב-`exit`, ואינו
  /// משאיר סימון שיתחיל אותה בפתיחה הבאה.
  Future<bool> _closeApproved(bool approved) async {
    if (!approved) return false;
    _closing = true;
    _wakeSynchronization?.call();
    if (_launcherFirstThen != null) await _afterLauncherUpdate.clear();
    return true;
  }

  bool _closing = false;

  /// עוצר מסירות וממתין להן. מסירה שלא חזרה אחרי [closeDeliveryPatience] אינה
  /// נקטעת: המשתמש בוחר בין המשך המתנה לחזרה לכלי (`false`).
  Future<bool> _stopDeliveries() async {
    final idle = _plugins.stopDeliveriesAndWait().then((_) => true);
    while (!await idle.timeout(closeDeliveryPatience, onTimeout: () => false)) {
      if (!await prompts.keepWaitingForDeliveries()) {
        _plugins.resumeDeliveries();
        return false;
      }
    }
    return true;
  }

  /// "מתכונן" נפתח מיד, גם מ"נסה שוב"; זרימה שחזרה בלי להתחיל סוגרת אותו.
  /// [forceSemantic] — ראו [MirrorDownloadFlow.downloadAll].
  Future<void> downloadAll({bool forceSemantic = false}) async {
    if (_blockedByReadOnly() || tasks.downloadInProgress) return;
    if (!settings.settings.hasSyncSelection) {
      prompts.notifyNoSyncSelection();
      return;
    }
    if (downloadBlocked) {
      UiSnack.show(AppL10n.strings.guide.downloadBusySnack);
      return;
    }
    final request = ++_downloadRequest;
    if (_foundNothing != null) _update(() => _foundNothing = null);
    tasks.prepareDownload();
    await _downloads.downloadAll(forceSemantic: forceSemantic);
    if (isActive) unawaited(_measureDriveFree());
    // בקשה שבוטלה לא סוגרת את המסך של בקשה חדשה שנפתחה אחריה.
    if (isActive && request == _downloadRequest) tasks.abandonDownload();
    _onChange();
  }

  int _downloadRequest = 0;

  /// "נסה שוב" בהערה על קבצים שלא ירדו. הספרייה רצה בשבילם ממילא (ההוכחה
  /// סופרת אותם), וההורדה מחשבת מחדש מה נכשל.
  Future<void> retryFailedDownloads() =>
      downloadAll(forceSemantic: _library.semanticDownloadFailed);

  /// "ביטול" ב"מתכונן להורדה": המסך נסגר, והזרימה עוצרת אחרי הבדיקה ברשת.
  void abandonPreparingDownload() {
    if (_synchronizingAll && _downloads.isPreparing) {
      _update(() => _synchronizationCancelled = true);
    }
    _downloads.abandonPreparing();
    tasks.abandonDownload();
  }

  /// "עדכון כאן". מ"אוצריא — מתקדם" [reinstallApp] — אותה גרסה שוב; מדף
  /// הספרייה [fullLibrary] — הספרייה המלאה במקום עדכון שנכשל.
  Future<void> updateHere(
    List<GuidanceItem> items, {
    bool reinstallApp = false,
    bool fullLibrary = false,
  }) async {
    if (!_canStartUpdateHere) return;
    // נאמר לפני ההתחלה: השלב שנשמט לא יופיע במסך הסיום.
    if (_waitReason(items) case final reason?) UiSnack.show(reason);
    await _updateHere.run(
      items,
      reinstallApp: reinstallApp,
      fullLibrary: fullLibrary,
      blocked: () => installsBlockedByDownload,
    );
  }

  /// הורדה שרצה ברקע אינה סיבה לחכות; רק "עדכון כאן" אחר, יציאה, או הורדה
  /// שעוד מתכוננת (התוכנית לא ידועה, והמסך שלה בחזית).
  bool get _canStartUpdateHere =>
      isActive &&
      !tasks.updateInProgress &&
      !exitPending &&
      !(tasks.downloadInProgress && !tasks.downloadHidden);

  /// הכפתור שבהודעה בבית: אותו חלון ואותה זרימה כמו "עדכון המחשב הזה".
  /// בלי אוצריא אין לאן לכתוב — וזרימה בלעדיה הייתה מריצה את מתקין התוכנה.
  Future<void> answerSemanticConsent() async {
    if (!_canStartUpdateHere) return;
    if (_otzaria.currentVersion == null) return;
    if (installsBlockedByDownload.contains(GuidanceItem.library)) {
      UiSnack.show(AppL10n.strings.task.installWaitsForDownloadSnack);
      return;
    }
    if (await _updateHere.run(const [GuidanceItem.library],
            blocked: () => installsBlockedByDownload) ||
        !isActive) {
      return;
    }
    await grantSemanticConsent();
  }

  /// למה שלבים שנבחרו ממתינים, או `null`: הורדה שכותבת את המראה, או פעולה
  /// בחנות (סנכרון, העתקה, מסירות שעוד נשלחות) כשאין הורדה.
  String? _waitReason(Iterable<GuidanceItem> items) {
    final blocked = items.where(installsBlockedByDownload.contains);
    if (blocked.isEmpty) return null;
    if (blocked.any((item) => item != GuidanceItem.plugins) ||
        mirrorBeingWritten.contains(MirrorComponent.plugins)) {
      return AppL10n.strings.task.installWaitsForDownloadSnack;
    }
    final t = AppL10n.strings.plugins;
    if (_plugins.isSyncing) return t.actionsBlockedSyncing;
    if (_plugins.isExporting) return t.actionsBlockedExporting;
    if (_plugins.isApplyingFilter) return t.actionsBlockedElsewhere;
    return t.actionsBlockedDelivering;
  }

  Future<void> retryUpdateHere() async {
    if (tasks.updateInProgress || exitPending || !isActive) return;
    final requested = tasks.updateTask?.request?.items ?? const [];
    final reason = _waitReason(requested);
    final waits = reason != null;
    if (reason != null) UiSnack.show(reason);
    if (await _updateHere.retry(blocked: () => installsBlockedByDownload) ||
        !isActive) {
      return;
    }
    tasks.dismiss();
    if (!waits) UiSnack.show(AppL10n.strings.task.retryNothingSnack);
  }

  void stopWaitingForSetup() => _updateHere.stopWaiting();

  /// "פתיחת אוצריא". הכשל נאמר מיד: הבית מציג את `errorMessage` רק כשהבדיקה
  /// עצמה נכשלה, ובלי זה הלחיצה נראתה כאילו לא קרתה.
  Future<void> launchOtzaria() async {
    final error = await _otzaria.launch();
    if (error != null && isActive) {
      UiSnack.showError(error.split('\n').first);
    }
  }

  Future<bool> _refreshStaleOnlineChecks(AppSettings s) async {
    final stale = StaleOnlineChecks.of(
      s,
      app: OnlineCheckStamp(
        checkedAt: _otzaria.onlineCheckedAt,
        error: _otzaria.onlineCheckError,
      ),
      library: OnlineCheckStamp(
        checkedAt: _library.onlineCheckedAt,
        error: _library.onlineCheckError,
      ),
      catalog: OnlineCheckStamp(
        checkedAt: _plugins.onlineCheckedAt,
        error: _plugins.onlineCheckError,
      ),
      storeApp: OnlineCheckStamp(
        checkedAt: _plugins.storeAppCheckedAt,
        error: _plugins.storeAppCheckError,
      ),
      semanticUnchecked: _library.semanticAnswerMissing,
    );
    if (!stale.any) return false;
    final ownsCheckingFlag = !_isCheckingOnline;
    if (ownsCheckingFlag) _update(() => _isCheckingOnline = true);
    try {
      await Future.wait([
        if (stale.app) _otzaria.checkOnline(),
        if (stale.library) _library.checkOnline(),
        if (stale.plugins) _plugins.checkOnline(),
      ]);
    } finally {
      if (ownsCheckingFlag && isActive) {
        _update(() => _isCheckingOnline = false);
      }
    }
    return true;
  }

  Future<DownloadRollback> _captureDownloadRollback() =>
      CancelledDownloadRollback.capture(
        otzaria: _otzaria,
        library: _library,
        plugins: _plugins,
        mirrorDirs: downloadMirrorDirs,
        defender: _defender,
      );

  void _rebuild() {
    if (!isActive) return;
    _syncSleepInhibition();
    notifyListeners();
    _offers.resume();
  }

  Future<void> _sweepMirrorJunk() async {
    final freed = await MirrorJunkSweeper(dataDir: dataDir).sweep();
    if (freed > 0) {
      AppLogger.instance.info('ניקוי המראה פינה ${formatBytes(freed)}');
    }
  }

  /// מציע ומוסר לאוצריא את בקשת עדכון אינדקס החיפוש. הסימון נמחק רק אחרי
  /// מסירה מוצלחת — סירוב או כשל משאירים אותו, וההצעה תחזור.
  Future<void> requestLibraryReindex() async {
    if (!_library.hasPendingReindex || !isActive) return;

    final approved = await prompts.confirmLibraryReindex();
    if (!approved) return;
    await deliverLibraryReindex();
  }

  /// מוסר את הבקשה בלי לשאול — הלחיצה במסך הסיום היא האישור.
  Future<void> deliverLibraryReindex() async {
    if (!_library.hasPendingReindex || !isActive) return;
    final t = AppL10n.strings.libraryScreen;
    if (await _otzaria.requestLibraryReindex()) {
      await _library.markReindexRequestDelivered();
      UiSnack.showSuccess(t.reindexRequestedSnack);
      return;
    }
    UiSnack.showError(t.reindexFailedSnack(_otzaria.errorMessage ?? ''));
  }

  Future<void> openLogFolder() async {
    final logger = AppLogger.instance;
    if (await FileReveal.revealDirectory(logger.logDir)) return;
    UiSnack.show(AppL10n.strings.shell.logPathFallback(logger.filePath));
  }

  /// אישורי התוכנות הנוספות נשמרים במחשב, לעולם לא על הכונן.
  static String? _customAppsTrustFile() {
    final dir = AppPaths.machineStateDir(
      Platform.environment,
      isWindows: Platform.isWindows,
      isMacOS: Platform.isMacOS,
    );
    return dir == null ? null : p.join(dir, 'custom_apps_trust.json');
  }

  /// "בדוק עכשיו" ו"בדוק שוב" בבית: הכונן והמחשב, ואז האתר. בכונן מוגן —
  /// רק הבדיקה המקומית. `checkAll` כולל את ההתקנה האוטומטית, אם היא דלוקה.
  Future<void> checkNow() async {
    if (checkNowBlocked || isCheckingNow || !isActive) return;
    await _asCheck(() async {
      await checkAll();
      if (!isActive || readOnly) return;
      _library.forgetDownloadFailures();
      await checkOnline();
    });
    // "בדוק עכשיו" שנכשל ברשת מוכיח מחשב לא מחובר — גם כשהבדיקה בעלייה כבויה.
    await registerPendingMachine();
  }

  Future<void> _asCheck(Future<void> Function() check) async {
    _update(() => _checkingNow = true);
    try {
      await check();
    } finally {
      if (isActive) _update(() => _checkingNow = false);
    }
  }

  /// Ctrl+R/F5: קורא מחדש מה מותקן ומה יש על הכונן, בלי ההצעות של העלייה.
  Future<void> refreshFromKeyboard() async {
    // לא `longTaskRunning` עצמו: `isBlocked` של ההורדה נשען עליו, והיה
    // עוצר את ההורדה של המשימה עצמה.
    if (longTaskRunning || tasks.anyRunning) return;
    await _launcherFlow.checkMirror();
    if (!isActive) return;
    await _otzaria.checkForUpdate();
    if (!isActive) return;
    unawaited(_plugins.refreshInstalled());
    await _library.checkForUpdate();
    _markChecked();
  }
}

class _SessionDownloadHost implements MirrorDownloadHost {
  _SessionDownloadHost(this._session);

  final AppSession _session;

  @override
  bool get isActive => _session.isActive;

  // לא `longTaskRunning`: ההורדה עצמה חלק ממנו, והייתה עוצרת את עצמה.
  @override
  bool get isBlocked => _session.downloadBlocked;

  @override
  bool blocksComponent(MirrorComponent component) => switch (component) {
        MirrorComponent.plugins => _session._plugins.isSyncing ||
            _session._plugins.isReadingMirror ||
            _session._plugins.isApplyingFilter ||
            _session._plugins.isUpdatingAll,
        // סנכרון עצמאי בוחר גרסאות לפי המתקין שהיה מתחלף תחתיו.
        MirrorComponent.app => _session._plugins.isSyncing,
        MirrorComponent.library => false,
        // ההחלה כאן ומחיקת החבילה קוראות וכותבות את אותה תיקייה.
        MirrorComponent.defender =>
          _session._defender.isApplying || _session._defender.isRemoving,
      };

  @override
  bool get mirrorInUse =>
      _session._launcherUpdate.isDownloading ||
      _session.tasks.updateInProgress ||
      _session._installingHere ||
      _session._plugins.isSyncing ||
      _session._plugins.isReadingMirror ||
      _session._plugins.isApplyingFilter;

  @override
  void downloadBlocked() =>
      UiSnack.show(AppL10n.strings.guide.downloadBusySnack);

  @override
  AppSettings get settings => _session.settings.settings;

  @override
  Future<bool> refreshStaleOnlineChecks(AppSettings s) =>
      _session._refreshStaleOnlineChecks(s);

  @override
  Future<SemanticSearchAnswer?> confirmSemanticSearch() async {
    final answer = await _session.tasks.askBeforeDownload();
    if (answer != null && answer.remember && _session.isActive) {
      final settings = _session.settings;
      unawaited(settings.update(
        settings.settings.copyWith(
          semanticDownload: answer.download
              ? SemanticDownloadPreference.always
              : SemanticDownloadPreference.never,
        ),
      ));
    }
    return answer;
  }

  @override
  Future<DownloadRollback> captureRollback() =>
      _session._captureDownloadRollback();

  @override
  Future<void> sweepMirror() => _session._sweepMirrorJunk();

  @override
  Future<void> writeMirrorApiIndex() =>
      _session._library.rewriteMirrorApiIndex();

  @override
  void stateChanged() {
    final flow = _session._downloads;
    if (flow.isDownloading) {
      _session.tasks.downloadRunning(
        flow.activeComponents,
        expectedBytes: _session.expectedDownloadBytes,
      );
    }
    _session._rebuild();
  }

  @override
  void downloadSnapshotFailed(Object error) {
    AppLogger.instance.info('mirror snapshot failed: $error');
    _session.tasks.downloadFailed(
      DownloadFailure(DownloadFailureKind.snapshot, details: '$error'),
    );
  }

  @override
  void downloadCancelled({
    Object? revertError,
    List<MirrorComponent> kept = const [],
  }) {
    if (revertError != null) {
      AppLogger.instance
          .info('revert after cancelled download failed: $revertError');
    }
    _session.tasks.downloadCancelled(
      revertFailed: revertError != null,
      kept: kept,
    );
  }

  @override
  void downloadEnded() {}

  @override
  void downloadFoundNothing({required bool rechecked}) =>
      _session._update(() => _session._foundNothing =
          rechecked ? FoundNothing.rechecked : FoundNothing.earlierCheck);

  @override
  void downloadCrashed(
    Object error,
    StackTrace stackTrace, {
    bool abandoned = false,
  }) {
    AppLogger.instance.error('ההורדה נעצרה בחריג', error, stackTrace);
    final task = _session.tasks.downloadTask;
    if (abandoned ||
        task is! DownloadTask ||
        task.isFinished ||
        task.phase == DownloadTaskPhase.question) {
      return;
    }
    _session.tasks.downloadFailed(
      DownloadFailure(DownloadFailureKind.other, details: '$error'),
    );
  }

  @override
  void downloadFinished({
    required List<MirrorComponent> failed,
    required List<MirrorComponent> skipped,
  }) {
    final s = _session;
    final task = s.tasks.downloadTask;
    final libraryRan = task is DownloadTask &&
        task.components.contains(MirrorComponent.library) &&
        !skipped.contains(MirrorComponent.library);
    final notes = libraryRan ? s._library.downloadNotes : const <String>[];
    if (failed.isEmpty) {
      s.tasks.downloadDone(skipped: skipped, notes: notes);
    } else if (failed.length == 1 &&
        failed.single == MirrorComponent.library &&
        s._library.downloadNeedsOtzariaInstaller) {
      s.tasks.downloadFailed(DownloadFailure(
        DownloadFailureKind.libraryInstaller,
        components: failed,
      ));
    } else {
      s.tasks.downloadFailed(
          classifyDownloadFailure(
            failed: failed,
            errors: {
              MirrorComponent.app: s._otzaria.downloadError,
              MirrorComponent.library: s._library.downloadError,
              MirrorComponent.plugins: s._plugins.errorMessage ??
                  s._plugins.syncRefusal ??
                  s._plugins.shabbatNotice,
              MirrorComponent.defender: s._defender.downloadError,
            },
            causes: {
              MirrorComponent.app: s._otzaria.downloadCause,
              MirrorComponent.library: s._library.downloadCause,
              MirrorComponent.plugins:
                  s._plugins.syncCause ?? s._plugins.storeAppCause,
              MirrorComponent.defender: s._defender.downloadCause,
            },
            shabbat: s._plugins.shabbatNotice != null,
          ),
          notes: notes);
    }
  }
}

class _SessionUpdateHost implements UpdateHereHost {
  _SessionUpdateHost(this._session);

  final AppSession _session;

  @override
  bool get isActive => _session.isActive;

  @override
  ShellTasks get tasks => _session.tasks;

  @override
  Future<bool> isOtzariaRunning() => _session.refreshProcessState();

  @override
  Future<bool> closeOtzaria() => _session.closeOtzaria();

  @override
  void closeFailed() =>
      UiSnack.showError(AppL10n.strings.common.closeOtzariaFailedSnack);

  @override
  Future<bool> semanticConsentUnanswered() async {
    await _session.loadSemanticConsentAnswer();
    return _session.semanticConsentUnanswered;
  }

  @override
  Future<bool?> askSemanticConsent() =>
      _session.prompts.askSemanticConsentBeforeUpdate();

  @override
  Future<void> declineSemanticConsent() =>
      _session._recordSemanticConsentAnswer();

  @override
  Future<String?> grantSemanticConsent() =>
      _session._writeSemanticConsent(snack: false);
}

class _SessionLauncherHost implements LauncherUpdateHost {
  _SessionLauncherHost(this._session);

  final AppSession _session;

  @override
  bool get isActive =>
      _session.isActive &&
      (_session._launcherFirstThen != AfterLauncherUpdate.synchronizeAll ||
          !_session._synchronizationCancelled);

  @override
  bool get isReadOnly => _session.readOnly;

  @override
  bool blockedByReadOnly() => _session._blockedByReadOnly();

  @override
  bool get wouldInterrupt => _session.exitWouldInterrupt;

  @override
  Future<void> settleBackgroundWork() => _session._searchFeedback.stopAndWait();

  @override
  Future<bool> confirmInstall(String version) =>
      _session._confirmLauncherInstall(version);

  @override
  void notify(LauncherUpdateNotice notice, {String? detail}) =>
      _session.prompts.notifyLauncherUpdate(notice, detail ?? '');
}
