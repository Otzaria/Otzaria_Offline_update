import 'dart:async';
import 'dart:io';

import 'package:error_reports_manager/error_reports_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;

import '../controllers/app_reports_controller.dart';
import '../controllers/download_plan.dart';
import '../controllers/error_reports_controller.dart';
import '../controllers/launcher_update_flow.dart';
import '../controllers/otzaria_module_controller.dart' show OtzariaModuleStatus;
import '../controllers/plugins_module_controller.dart' show PluginsModuleStatus;
import '../controllers/search_feedback_controller.dart';
import '../flows/library_flows.dart'
    show
        capturePersonalVersion,
        pickLibraryInstallDir,
        showLibraryChangesDialog;
import '../services/after_launcher_update_store.dart';
import '../services/app_paths.dart';
import '../services/dialog_queue.dart';
import '../services/drive_mode.dart';
import '../services/file_reveal.dart';
import '../services/notices_seen_store.dart';
import '../services/sleep_inhibitor.dart';
import '../settings/app_settings.dart';
import '../settings/safer_mode.dart';
import '../settings/settings_controller.dart';
import '../shell/app_session.dart';
import '../shell/home_guidance.dart';
import '../shell/home_guidance_session.dart';
import '../shell/session_prompts.dart';
import '../shell/shell_keys.dart';
import '../shell/shell_navigator.dart';
import '../shell/shell_tasks.dart';
import '../theme/theme_exports.dart';
import '../widgets/widgets_exports.dart';
import 'android_update_page.dart';
import 'app_report/app_report_dialog.dart';
import 'app_report/app_reports_page.dart';
import 'app_report/crash_prompt_dialog.dart';
import 'custom_apps/custom_apps_manage_page.dart';
import 'custom_apps/custom_apps_screen.dart';
import 'defender/defender_page.dart';
import 'defender/defender_task_card.dart';
import 'error_reports_flow.dart';
import 'help/help_page.dart';
import 'home/home_page.dart';
import 'home/home_progress.dart';
import 'home/home_view_model.dart';
import 'home/personal_scope_dialog.dart';
import 'home/whats_new_dialog.dart';
import 'launcher/launcher_update_page.dart';
import 'library_screen.dart';
import 'otzaria_advanced_page.dart';
import 'plugins/plugin_download_filter_page.dart';
import 'plugins/plugins_screen.dart';
import 'reports/reports_page.dart';
import 'reports_upload_flow.dart';
import 'settings_screen.dart';
import 'tasks/download_overall.dart';
import 'tasks/download_task_view.dart';
import 'tasks/task_parts.dart';
import 'tasks/update_here_task_view.dart';

/// כפתור השפה שבמסך הפתיחה: עברית ↔ אנגלית, ונשמר בהגדרות.
Future<void> toggleAppLanguage(SettingsController settings) {
  final current = settings.settings;
  final next = current.language == AppLanguage.hebrew
      ? AppLanguagePreference.english
      : AppLanguagePreference.hebrew;
  return settings.update(current.copyWith(languagePreference: next));
}

/// Esc בשדה טקסט (חיפוש בחנות) יוצא מהשדה ולא חוזר לבית. `true` — יצא.
@visibleForTesting
bool leaveTextField() {
  final focus = FocusManager.instance.primaryFocus;
  if (focus?.context?.findAncestorStateOfType<EditableTextState>() == null) {
    return false;
  }
  focus!.unfocus();
  return true;
}

/// מסגרת האפליקציה: שורת כותרת מותאמת למעלה, ומתחתיה הגוף — הבית או דף
/// משנה שנפתח ממנו. אין סרגל ניווט ואין דף שמכסה את שורת הכותרת.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.dataDir,
    required this.settings,
    String? stateDir,
    this.readOnly = false,
    this.driveFull = false,
    this.mirrorLocked = false,
    String? prefsDir,
    this.runningLocator = const RunningOtzariaLocator(),
    this.showWindowButtons,
    this.noticesStore,
    this.appReports,
    this.sleepInhibitor,
    this.searchFeedback,
    this.errorReports,
  })  : _stateDir = stateDir,
        _prefsDir = prefsDir;

  /// התיקייה שלצד התוכנה — המראה, כלומר המקור שממנו קוראים ומתקינים.
  final String dataDir;

  final String? _stateDir;

  /// לאן נכתבים לוג, הגדרות ומצב. זהה ל-[dataDir] בהרצה רגילה — ראו
  /// [AppPaths.stateDir].
  String get stateDir => _stateDir ?? dataDir;

  /// קובצי המצב יושבים בתיקיית הלוגים — ראו [AppPaths.stateFilesDir].
  String get stateFilesDir => p.join(stateDir, AppPaths.logsDirName);

  final bool readOnly;
  final bool driveFull;
  final bool mirrorLocked;
  final String? _prefsDir;

  /// איסוף דוחות כבוי רק כשגם תיקיות הנתונים אינן כתיבות.
  bool get reportsBlocked =>
      reportsBlockedFor(readOnly: readOnly, mirrorLocked: mirrorLocked);

  final SettingsController settings;

  /// בדיקת "אוצריא פתוחה?" — מוזרקת כדי שבדיקות widget לא יריצו בדיקה
  /// אמיתית ב-isolate, שמשאירה טיימר תלוי ומפילה את הבדיקה.
  final RunningOtzariaLocator runningLocator;

  /// ראו [AppTitleBar.showWindowButtons] — מוזרק `false` בבדיקות widget.
  final bool? showWindowButtons;

  /// "אילו הודעות הוצגו". מוזרק בבדיקות: קריאת דיסק אמיתית אינה מסתיימת
  /// בתוך ה-fake-async, ובלי זה הודעה יכולה לצוץ באמצע בדיקה שאינה שלה.
  final NoticesSeenStore? noticesStore;

  /// הדיווחים של הלאנצ'ר על עצמו — נוצר ב-`main`, ו-`null` בבדיקות: הוא
  /// מפעיל טיימר שליחה ופונה לרשת.
  final AppReportsController? appReports;

  final SleepInhibitor? sleepInhibitor;

  /// מוזרק בבדיקות; המסגרת לוקחת עליו בעלות ומשחררת אותו בפירוק.
  final SearchFeedbackController? searchFeedback;

  /// מוזרק בבדיקות; המסגרת לוקחת עליו בעלות ומשחררת אותו בפירוק.
  final ErrorReportsController? errorReports;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> implements SessionPrompts {
  late final AppSession _session;
  late final ShellNavigator _navigator = ShellNavigator(canEnter: _canEnter);

  late final DialogQueue _dialogs = DialogQueue(
    isActive: () => mounted,
    isBlocked: () =>
        _session.exitPending || !(ModalRoute.of(context)?.isCurrent ?? true),
  );

  @visibleForTesting
  AppSession get session => _session;

  @visibleForTesting
  ShellNavigator get navigator => _navigator;

  @override
  void initState() {
    super.initState();
    _session = AppSession(
      dataDir: widget.dataDir,
      stateDir: widget.stateDir,
      settings: widget.settings,
      prompts: this,
      readOnly: widget.readOnly,
      driveFull: widget.driveFull,
      mirrorLocked: widget.mirrorLocked,
      prefsDir: widget._prefsDir,
      runningLocator: widget.runningLocator,
      noticesStore: widget.noticesStore,
      appReports: widget.appReports,
      sleepInhibitor: widget.sleepInhibitor,
      searchFeedback: widget.searchFeedback,
      errorReports: widget.errorReports,
    )
      ..addListener(_onSessionChange)
      ..addListener(_onSessionChangeInStore);
    _session.tasks.addListener(_onTasks);
    _navigator
      ..addListener(_onSessionChange)
      ..addListener(_onNavigation);
    _session.start();
  }

  @override
  void dispose() {
    _session.tasks.removeListener(_onTasks);
    _dialogs.dispose();
    _faqEditRequest.dispose();
    _navigator
      ..removeListener(_onSessionChange)
      ..removeListener(_onNavigation)
      ..dispose();
    _session
      ..removeListener(_onSessionChange)
      ..removeListener(_onSessionChangeInStore)
      ..dispose();
    super.dispose();
  }

  void _onSessionChange() {
    if (!mounted) return;
    if (_navigator.section == ShellSection.settings &&
        onlineState(_session) != true) {
      _navigator.closeAppReports();
    }
    setState(() {});
  }

  /// משימה שנפתחה מוצגת מיד בשכבה מעל הגוף, ונעלמת כשהיא נסגרת.
  void _onTasks() {
    if (!mounted) return;
    if (_session.tasks.hasTask) {
      _navigator.showTask();
    } else {
      _navigator.endTask();
    }
    setState(() {});
  }

  /// מה שמוצג בחנות "מוזכר" — גם תוסף שהגיע בסנכרון בזמן שהמשתמש בה, כדי
  /// שלא יופיע אחר כך בבית כ"חדש".
  void _onNavigation() {
    if (_navigator.section == ShellSection.plugins && !_navigator.showsTask) {
      unawaited(_session.markPluginsVisited());
    }
  }

  void _onSessionChangeInStore() {
    // כיבוי ההצגה כשהדף פתוח: לא משאירים את החלון על מקטע שאין אליו כניסה.
    if (_navigator.section == ShellSection.android &&
        !_navigator.showsTask &&
        !_session.settings.settings.showAndroid) {
      unawaited(_navigator.select(ShellSection.home));
    }
    // תוסף שנמחק בסנכרון בזמן שפרטיו מוצגים — חוזרים לרשימה, כדי שחזרה אחת תספיק.
    if (_navigator.current case PluginDetailRoute(:final id)
        when _session.plugins.status == PluginsModuleStatus.ready &&
            _session.plugins.byId(id) == null) {
      _navigator.back();
    }
    if (_navigator.section == ShellSection.plugins &&
        !_navigator.showsTask &&
        _session.newPluginsForHome.isNotEmpty) {
      unawaited(_session.markPluginsVisited());
    }
  }

  @override
  Future<T?> runDialog<T>(Future<T> Function() body, {bool forever = false}) =>
      _dialogs.run(body, forever: forever);

  @override
  Future<bool?> showCrashPrompt(
    AppReportsController reports,
    CrashCandidate candidate,
  ) =>
      _dialogs.run(
        () async {
          await showCrashPromptDialog(
            context,
            reports: reports,
            candidate: candidate,
            saferMode: _session.saferMode,
          );
          return true;
        },
        forever: true,
      );

  @override
  Future<bool> confirmLauncherInstall(String version, {String? whatsNew}) {
    final t = context.strings.launcherUpdate;
    return showTwoActionsDialog(
      context: context,
      title: t.readyDialogTitle,
      content: t.readyDialogContent(version),
      customContent: whatsNew == null
          ? null
          : WhatsNewSection(heading: t.whatsNewHeading, markdown: whatsNew),
      confirmText: t.readyDialogConfirm,
    );
  }

  @override
  void notifyLauncherUpdate(LauncherUpdateNotice notice, String detail) {
    final t = AppL10n.strings.launcherUpdate;
    switch (notice) {
      case LauncherUpdateNotice.downloaded:
        UiSnack.showSuccess(t.downloadedSnack(detail));
      case LauncherUpdateNotice.busy:
        UiSnack.show(t.busyNotice);
      case LauncherUpdateNotice.installing:
        UiSnack.show(t.installingSnack);
      case LauncherUpdateNotice.installFailed:
        UiSnack.showError(detail);
      case LauncherUpdateNotice.manualRestart:
        UiSnack.show(t.manualRestartNotice);
    }
  }

  @override
  void notifyNoSyncSelection() {
    UiSnack.show(AppL10n.strings.guide.noSyncSelectionNote);
  }

  @override
  Future<bool> confirmCancelDownload() {
    final t = context.strings.home;
    return showWarningDialog(
      context: context,
      title: t.cancelDownloadDialogTitle,
      content: t.cancelDownloadPrompt,
      cancelText: t.cancelDownloadKeepGoing,
      confirmText: t.cancelDownloadButton,
    );
  }

  @override
  Future<bool> confirmClose({required bool downloading}) {
    final t = context.strings.shell;
    return showWarningDialog(
      context: context,
      title: t.closeWhileBusyTitle,
      content: downloading
          ? t.closeWhileDownloadingPrompt
          : t.closeWhileInstallingPrompt,
      cancelText: t.closeWhileBusyKeepGoing,
      confirmText: downloading
          ? t.closeWhileDownloadingConfirm
          : t.closeWhileInstallingConfirm,
    );
  }

  @override
  Future<bool> keepWaitingForDeliveries() {
    final t = context.strings.shell;
    return showTwoActionsDialog(
      context: context,
      title: t.closeWaitingDeliveryTitle,
      content: t.closeWaitingDeliveryPrompt,
      cancelText: t.closeWaitingDeliveryBack,
      confirmText: t.closeWaitingDeliveryWait,
    );
  }

  @override
  Future<bool> confirmLibraryReindex() {
    final t = context.strings.libraryScreen;
    return showTwoActionsDialog(
      context: context,
      title: t.reindexDialogTitle,
      content: t.reindexDialogContent,
      confirmText: t.reindexDialogConfirm,
    );
  }

  @override
  Future<PersonalScopeAnswer?> askPersonalScope() =>
      showPersonalScopeDialog(context);

  @override
  Future<bool> confirmPersonalMode() => confirmPersonalModeDialog(context);

  @override
  Future<void> uploadReports({
    bool confirmLargeBatch = true,
    required bool Function() isCancelled,
    required void Function(bool active) onActiveChanged,
    required void Function(bool uploading) onUploadingChanged,
  }) =>
      uploadAllReports(
        context,
        errorReports: _session.errorReports,
        confirmLargeBatch: confirmLargeBatch,
        isCancelled: isCancelled,
        onActiveChanged: onActiveChanged,
        onUploadingChanged: onUploadingChanged,
      );

  Future<bool> _goTo(ShellSection section) {
    return _navigator.select(section);
  }

  Future<void> _openNewPlugins() async {
    if (await _goTo(ShellSection.plugins) && mounted) {
      _session.plugins.showNewPlugins();
    }
  }

  /// שער הניווט: ההגדרות (וניהול התוכנות שתחתן) נעולות במצב הסייפר. השער
  /// בנווט ולא במסך, כי מסך שנבנה נשאר בעץ ושער בתוכו היה נשאר פתוח.
  FutureOr<bool> _canEnter(ShellSection section) {
    final saferMode = _session.saferMode;
    if (section != ShellSection.settings || !saferMode.isLocked) return true;
    return _unlockSaferMode(saferMode);
  }

  Future<bool> _unlockSaferMode(SaferModeGate saferMode) async {
    final unlocked = await showSaferModePasswordDialog(
      context,
      storedPassword: widget.settings.settings.saferModePassword,
      hint: context.strings.saferMode.verifySettingsHint,
      confirmText: context.strings.saferMode.enterButton,
    );
    if (!unlocked || !mounted) return false;
    saferMode.unlock();
    return true;
  }

  void _openHelp() => unawaited(_goTo(ShellSection.help));

  /// "עריכת השאלות הנפוצות" בהגדרות — דף העזרה נכנס לעריכה כשהוא מוצג.
  final ValueNotifier<bool> _faqEditRequest = ValueNotifier(false);

  /// מעל ההגדרות, כך שחזרה מהעריכה מחזירה אליהן. הבקשה אחרי הניווט: ניווט
  /// שנחסם לא משאיר את הדף במצב עריכה.
  Future<void> _editFaq() async {
    if (await _navigator.push(const FaqEditRoute())) {
      _faqEditRequest.value = true;
    }
  }

  void _toggleLanguage() => unawaited(toggleAppLanguage(widget.settings));

  List<GuidanceItem> get _hereItems =>
      homeViewModelOf(_session).guidance.hereItems;

  void _updateHere() => unawaited(_session.updateHere(_hereItems));

  void _updateHereLauncherFirst() =>
      unawaited(_session.launcherFirst(AfterLauncherUpdate.updateHere));

  /// מ"אוצריא — מתקדם" או מדף הספרייה — הרכיב הזה בלבד, באותו מסך משימה.
  void _updateOnly(
    GuidanceItem item, {
    bool reinstallApp = false,
    bool fullLibrary = false,
  }) =>
      unawaited(
        _session.updateHere(
          [item],
          reinstallApp: reinstallApp,
          fullLibrary: fullLibrary,
        ),
      );

  Future<void> _cleanInstall() async {
    final t = context.strings.appScreen;
    final confirmed = await showWarningDialog(
      context: context,
      title: t.cleanInstallTitle,
      content: t.cleanInstallDialogBody,
      subtitle: t.cleanInstallDialogWarning,
    );
    if (!confirmed || !mounted) return;

    await _session.updateHere([GuidanceItem.app], cleanInstall: true);
  }

  Future<void> _openLauncherFolder() async {
    final dir = _session.launcherUpdate.mirrorDir;
    if (await FileReveal.revealDirectory(dir)) return;
    UiSnack.show(AppL10n.strings.shell.folderPathFallback(dir));
  }

  VoidCallback? get _restartElevated =>
      Platform.isWindows && !_session.exitPending
          ? () => unawaited(_session.restartElevated())
          : null;

  /// "הצג התקדמות" מחזיר משימה שהוסתרה, או את דף הספרייה
  /// כשהעדכון התחיל ישירות ממנו.
  void _showProgress() {
    if (_session.tasks.updateHidden) {
      _session.tasks.showUpdate();
      return;
    }
    switch (homeViewModelOf(_session).task) {
      case HomeTask.downloading:
        _session.tasks.showDownload();
      case HomeTask.updatingLibrary:
        unawaited(_goTo(ShellSection.library));
      case _:
    }
  }

  void _showWhatsNew() => unawaited(
        showHomeWhatsNewDialog(
          context,
          otzaria: _session.otzaria,
          library: _session.library,
        ),
      );

  /// "איסוף לכונן": גילוי שאינו מעודכן נבנה מחדש מהספירה, בלי לאסוף.
  Future<void> _collectReports() async {
    final s = _session;
    await collectReportsToDrive(
      s.errorReports,
      readOnly: widget.reportsBlocked,
      isOtzariaRunning: s.refreshProcessState,
      disclosedReports: s.errorReportsToCollect,
    );
    if (mounted) await s.recountReportsToCollect();
  }

  late final HomeActions _homeActions = HomeActions(
    onInstallHere: _updateHereLauncherFirst,
    onUpdateHere: _updateHereLauncherFirst,
    onDownload: () => unawaited(
      _session.launcherFirst(AfterLauncherUpdate.download),
    ),
    onDownloadSemantic: () =>
        unawaited(_session.downloadAll(forceSemantic: true)),
    onSynchronizeAll: () => unawaited(_session.synchronizeAll()),
    onCancelSynchronization: () => unawaited(_session.cancelSynchronization()),
    onRetryFailedDownloads: () => unawaited(_session.retryFailedDownloads()),
    onLaunch: () => unawaited(_session.launchOtzaria()),
    onRecheck: () => unawaited(_session.checkNow()),
    onOpenSection: (section) => unawaited(_goTo(section)),
    onOpenNewPlugins: () => unawaited(_openNewPlugins()),
    onOpenSettings: () => unawaited(_goTo(ShellSection.settings)),
    onOpenPluginFilter: () =>
        unawaited(_navigator.push(const PluginFilterRoute())),
    onHelp: _openHelp,
    onToggleLanguage: _toggleLanguage,
    onDismissReportsIntro: () => unawaited(_session.dismissReportsIntro()),
    onDismissLegacyReports: () =>
        unawaited(_session.dismissLegacyReportsNotice()),
    onRestartElevated: () => unawaited(_session.restartElevated()),
    onDismissElevation: _session.dismissElevation,
    onOpenLauncherUpdate: () => unawaited(_goTo(ShellSection.launcher)),
    onShowProgress: _showProgress,
    onShowDownload: _session.tasks.showDownload,
    onWhatsNew: _showWhatsNew,
    onRecheckApp: () => unawaited(_session.otzaria.checkForUpdate()),
    onCloseOtzaria: _session.closeOtzaria,
    onPickLibraryFolder: () =>
        unawaited(pickLibraryInstallDir(context, _session.library)),
    onRegisterThisComputer: _registerHere,
  );

  void _registerHere() => unawaited(() async {
        await capturePersonalVersion(context, _session.library);
        await _session.afterManualRegistration();
      }());

  Widget _home() {
    final s = _session;
    return ListenableBuilder(
      // מוני הדיווחים והשליחה אינם מעירים את הסשן כולו.
      listenable: Listenable.merge([
        s.errorReports,
        s.faq,
      ]),
      builder: (context, _) {
        final model = homeViewModelOf(s);
        return HomePage(
          model: model,
          actions: _homeActions,
          taskProgress: model.guidance.primary == GuidancePrimary.taskInProgress
              ? HomeTaskProgress(
                  task: model.task,
                  otzaria: s.otzaria,
                  library: s.library,
                  plugins: s.plugins,
                  downloadOverall: _downloadOverallFraction,
                )
              : null,
          launcherProgress:
              LauncherDownloadPercent(controller: s.launcherUpdate),
          defenderUpdateVersion: Platform.isWindows && s.defender.driveIsNewer
              ? s.defender.packageForThisMachine?.newestVersion
              : null,
          defenderApplying: s.defender.isApplying,
        );
      },
    );
  }

  String _sectionLabel(BuildContext context, ShellSection section) {
    final g = context.strings.guide;
    return switch (section) {
      ShellSection.home => context.strings.shell.breadcrumbHome,
      ShellSection.otzaria => context.strings.pages.appAdvancedPageTitle,
      ShellSection.android => context.strings.android.title,
      ShellSection.library => g.tileLibrary,
      ShellSection.plugins => g.tilePlugins,
      ShellSection.customApps => g.tileCustomApps,
      ShellSection.reports => context.strings.pages.repCrumb,
      ShellSection.settings => context.strings.settings.title,
      ShellSection.help => context.strings.faq.title,
      ShellSection.launcher => context.strings.pages.selfCrumb,
      ShellSection.defender => context.strings.defender.crumb,
    };
  }

  /// דף הפרטים שמוצג עכשיו במקטע — נתיב בנווט, כך שחזרה ו-Esc מובילים
  /// לרשימה, ובכניסה מחדש למקטע מוצגת הרשימה.
  String? _detailId(ShellSection section) => switch (_navigator.current) {
        PluginDetailRoute(:final id) when section == ShellSection.plugins => id,
        CustomAppDetailRoute(:final id)
            when section == ShellSection.customApps =>
          id,
        _ => null,
      };

  void _showDetail(ShellSection section, String? id) {
    if (id == null) {
      if (_detailId(section) != null) _navigator.back();
      return;
    }
    unawaited(
      _navigator.push(
        section == ShellSection.plugins
            ? PluginDetailRoute(id)
            : CustomAppDetailRoute(id),
      ),
    );
  }

  /// ניהול התוכנות הנוספות — דף בתוך מקטע ההגדרות.
  bool _managesApps(ShellSection section) =>
      section == ShellSection.settings &&
      _navigator.current is CustomAppsManageRoute;

  bool _filtersPlugins(ShellSection section) =>
      section == ShellSection.settings &&
      _navigator.current is PluginFilterRoute;

  bool _viewsAppReports(ShellSection section) =>
      section == ShellSection.settings &&
      _navigator.current is AppReportsRoute &&
      onlineState(_session) == true;

  String? _detailLabel(ShellSection section, String id) => switch (section) {
        ShellSection.plugins => _session.plugins.byId(id)?.name,
        ShellSection.customApps => _session.customApps.apps
            .where((app) => app.descriptor.id == id)
            .firstOrNull
            ?.descriptor
            .name,
        _ => null,
      };

  Widget _sectionWidget(BuildContext context, ShellSection section) {
    if (section == ShellSection.home) return _home();
    final screen = _subPage(section);
    final label = _sectionLabel(context, section);
    final detail = _detailId(section);
    final detailLabel = detail == null
        ? (_managesApps(section)
            ? context.strings.customApps.manageDialogTitle
            : _filtersPlugins(section)
                ? context.strings.pluginFilter.pageTitle
                : _viewsAppReports(section)
                    ? context.strings.appReports.manageTileTitle
                    : null)
        : _detailLabel(section, detail);
    return SubPageHeaderScope(
      header: SubPageHeader(
        onBack: _navigator.back,
        onHome: () => unawaited(_goTo(ShellSection.home)),
        trail: [
          if (detailLabel == null)
            (label: label, onTap: null)
          else ...[
            (label: label, onTap: _navigator.back),
            (label: detailLabel, onTap: null),
          ],
        ],
      ),
      child: screen,
    );
  }

  Widget _subPage(ShellSection section) {
    final s = _session;
    return switch (section) {
      ShellSection.android => AndroidUpdatePage(controller: s.android),
      ShellSection.otzaria => OtzariaAdvancedPage(
          otzaria: s.otzaria,
          settings: widget.settings,
          onInstallAdopted: s.plugins.refreshInstalled,
          saferMode: s.saferMode,
          busy: s.appInstallBlocked,
          onReinstall: () => _updateOnly(GuidanceItem.app, reinstallApp: true),
          onCleanInstall: () => unawaited(_cleanInstall()),
        ),
      ShellSection.customApps => CustomAppsScreen(
          controller: s.customApps,
          readOnly: widget.readOnly,
          mirrorLocked: widget.mirrorLocked,
          online: onlineState(s),
          onOpenManage: widget.readOnly
              ? null
              : () => unawaited(_navigator.push(const CustomAppsManageRoute())),
          detailId: _detailId(ShellSection.customApps),
          onDetailChanged: (id) => _showDetail(ShellSection.customApps, id),
        ),
      ShellSection.library => LibraryScreen(
          library: s.library,
          otzariaIsRunning: s.otzariaIsRunning,
          isDownloading: s.isDownloading,
          onProcessStateChanged: s.refreshProcessState,
          onCloseOtzaria: s.closeOtzaria,
          onRequestReindex: s.requestLibraryReindex,
          onGoToSettings: () => unawaited(_goTo(ShellSection.settings)),
          semanticOffer: s.onlineSemanticOffer,
          busy: s.libraryApplyBlocked,
          readOnly: widget.readOnly,
          mirrorLocked: widget.mirrorLocked,
          appInstalled: s.otzaria.currentVersion != null,
          appInstallable: switch (s.otzaria.status) {
            OtzariaModuleStatus.idle ||
            OtzariaModuleStatus.checking ||
            OtzariaModuleStatus.error =>
              null,
            final status => status == OtzariaModuleStatus.updateAvailable,
          },
          onUpdateHere: () => _updateOnly(GuidanceItem.library),
          onInstallFull: () =>
              _updateOnly(GuidanceItem.library, fullLibrary: true),
        ),
      ShellSection.plugins => PluginsScreen(
          controller: s.plugins,
          active: _navigator.section == ShellSection.plugins &&
              !_navigator.showsTask,
          reports: s.errorReports,
          appReports: widget.appReports,
          readOnly: widget.readOnly,
          online: onlineState(s),
          otzariaInstalled: s.otzaria.currentVersion != null,
          driveFull: widget.driveFull,
          mirrorLocked: widget.mirrorLocked,
          busyElsewhere: s.pluginActionsBlockedElsewhere,
          syncBlockedElsewhere: s.pluginSyncBlockedElsewhere,
          detailId: _detailId(ShellSection.plugins),
          onDetailChanged: (id) => _showDetail(ShellSection.plugins, id),
          onOpenHelp: _openHelp,
        ),
      ShellSection.reports => ReportsPage(
          errorReports: s.errorReports,
          connection: s.isCheckingOnline ? null : onlineState(s),
          isUploadingAll: s.uploadingReports,
          busy: s.reportsCollectBlocked,
          uploadBusy: s.reportsUploadBlocked,
          reportsToCollect: s.errorReportsToCollect,
          otzariaRunning: s.otzariaIsRunning,
          onCollect: () => unawaited(_collectReports()),
          onUpload: s.uploadReports,
          onStop: s.stopReports,
          readOnly: widget.reportsBlocked,
          driveFull: widget.driveFull,
          legacyNotice: s.showsLegacyReportsNotice,
          onDismissLegacy: () =>
              unawaited(_session.dismissLegacyReportsNotice()),
          appReports: widget.appReports,
          onCheckConnection:
              widget.readOnly ? null : () => unawaited(s.checkOnline()),
          checkingConnection: s.isCheckingOnline,
        ),
      ShellSection.launcher => LauncherUpdatePage(
          controller: s.launcherUpdate,
          readOnly: widget.readOnly,
          mirrorLocked: widget.mirrorLocked,
          busy: s.exitWouldInterrupt,
          onDownload: () => unawaited(s.downloadLauncherUpdate()),
          onInstall: () => unawaited(s.installLauncherUpdate()),
          onOpenFolder: () => unawaited(_openLauncherFolder()),
          onRestartElevated: _restartElevated,
          onCheck: s.checkNowBlocked ? null : () => unawaited(s.checkNow()),
          checking: s.isCheckingNow,
        ),
      ShellSection.defender => DefenderPage(
          controller: s.defender,
          scanPath: AppPaths.executableRoot(
            Platform.resolvedExecutable,
            isMacOS: false,
          ),
          readOnly: widget.readOnly,
          mirrorLocked: widget.mirrorLocked,
          downloadPending:
              s.mirrorBeingWritten.contains(MirrorComponent.defender),
        ),
      ShellSection.settings when _managesApps(section) => CustomAppsManagePage(
          controller: s.customApps,
          readOnly: widget.readOnly,
        ),
      ShellSection.settings when _filtersPlugins(section) =>
        PluginDownloadFilterPage(
          controller: s.plugins,
          readOnly: widget.readOnly,
          onDone: _navigator.back,
        ),
      ShellSection.settings
          when _viewsAppReports(section) && widget.appReports != null =>
        AppReportsPage(
          reports: widget.appReports!,
          connection: onlineState(s),
        ),
      ShellSection.settings => SettingsScreen(
          controller: widget.settings,
          onOpenLog: s.openLogFolder,
          launcherVersion: s.launcherUpdate.currentVersion,
          saferMode: s.saferMode,
          customApps: s.customApps,
          onManageCustomApps: () =>
              unawaited(_navigator.push(const CustomAppsManageRoute())),
          pluginFilter: (
            active: s.plugins.downloadFilter.isActive,
            excluded: s.plugins.hiddenByFilter -
                s.plugins.pendingFilterDecisions.length,
            pending: s.plugins.pendingFilterDecisions.length,
          ),
          onOpenPluginFilter: widget.readOnly
              ? null
              : () => unawaited(_navigator.push(const PluginFilterRoute())),
          readOnly: widget.readOnly,
          driveFull: widget.driveFull,
          mirrorLocked: widget.mirrorLocked,
          appReports: widget.appReports,
          // רק במחשב המחובר: במנותק אין מה לשלוח, ולכן גם אין מה לנהל.
          onOpenReports: onlineState(s) == true
              ? () => unawaited(_navigator.push(const AppReportsRoute()))
              : null,
          launcherUpdate: s.launcherUpdate,
          onOpenLauncherUpdate: () => unawaited(_goTo(ShellSection.launcher)),
          onOpenDefender: () => unawaited(_goTo(ShellSection.defender)),
          defenderPackageDownloadedAt: s.defender.newestPackageDownloadedAt,
          onEditFaq: () => unawaited(_editFaq()),
          // `select` ולא מעל ההגדרות: הדף אינו נעול, ו"חזרה" ממנו מובילה לבית.
          onOpenOtzariaAdvanced: () => unawaited(_goTo(ShellSection.otzaria)),
          personalMachines: s.library.registeredMachines,
          onChoosePersonal: (personal) =>
              s.choosePersonalScope(personal: personal),
          onRemoveMachine: s.homeTaskRunning
              ? null
              : (key) => unawaited(s.forgetRegisteredMachine(key)),
          onRegisterHere: s.homeTaskRunning || s.otzaria.currentVersion == null
              ? null
              : _registerHere,
          onAddMachine: s.homeTaskRunning
              ? null
              : (name, version) =>
                  unawaited(s.registerMachineManually(name, version)),
        ),
      ShellSection.help => HelpPage(
          faq: s.faq,
          onReportProblem: s.appReports == null
              ? null
              : () => showAppReportDialog(context, reports: s.appReports!),
          saferMode: s.saferMode,
          editRequests: _faqEditRequest,
          active: _navigator.section == ShellSection.help,
          readOnly: widget.readOnly,
        ),
      ShellSection.home => const SizedBox.shrink(),
    };
  }

  void _onEscape() {
    if (!leaveTextField()) _navigator.back();
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): () =>
            unawaited(_session.refreshFromKeyboard()),
        const SingleActivator(LogicalKeyboardKey.f5): () =>
            unawaited(_session.refreshFromKeyboard()),
        const SingleActivator(LogicalKeyboardKey.escape): _onEscape,
      },
      child: Focus(autofocus: true, child: _scaffold(context)),
    );
  }

  Widget _scaffold(BuildContext context) {
    final section = _navigator.section;
    return Scaffold(
      backgroundColor: AppSurfaces.panelBackground(context),
      // כפתורי החלון נשארים פעילים גם כשהיציאה ממתינה.
      body: Column(
        children: [
          AppTitleBar(
            onHelp: _openHelp,
            onSettings: () => unawaited(_goTo(ShellSection.settings)),
            activeTool: switch (section) {
              ShellSection.settings => TitleBarTool.settings,
              ShellSection.help => TitleBarTool.help,
              _ => null,
            },
            // משימה רצה אינה נעזבת — גלגל השיניים והעזרה מושבתים גם למראה.
            toolsEnabled: !_session.exitPending &&
                !(_navigator.showsTask && _session.tasks.isRunning),
            toolsDisabledHint: _session.exitPending
                ? null
                : _session.tasks.current is DownloadTask
                    ? context.strings.shell.toolsBusyDownloadTooltip
                    : context.strings.shell.toolsBusyTooltip,
            showWindowButtons: widget.showWindowButtons,
          ),
          Expanded(
            child: Stack(
              children: [
                AbsorbPointer(
                  absorbing: _session.exitPending || _session.closingDownload,
                  child: ExcludeFocus(
                    excluding: _session.exitPending || _session.closingDownload,
                    child: _body(context, section),
                  ),
                ),
                if (_session.closingDownload)
                  Positioned.fill(
                    child: ColoredBox(
                      key: ShellKeys.closingLayer,
                      color: AppSurfaces.panelBackground(context),
                      child: _closingView(context),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _closingView(BuildContext context) {
    final t = context.strings.shell;
    return TaskFrame(
      center: true,
      child: Column(
        children: [
          const SizedBox(
            width: 36,
            height: 36,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
          const SizedBox(height: 20),
          TaskHeading(title: t.closingTitle, body: t.closingBody),
        ],
      ),
    );
  }

  /// מקטע נבנה בכניסה הראשונה אליו ונשאר; רק המוצג מריץ טיקרים. משימה
  /// מוצגת בשכבה מעליהם, והמקטע שמתחתיה אינו מריץ טיקרים.
  Widget _body(BuildContext context, ShellSection current) {
    final task = _navigator.showsTask ? _session.tasks.current : null;
    return Stack(
      children: [
        IndexedStack(
          key: ShellKeys.sectionStack,
          index: current.index,
          children: [
            for (final section in ShellSection.values)
              _navigator.isBuilt(section)
                  ? TickerMode(
                      enabled: section == current && task == null,
                      // בועה בשכבת העל שדעיכתה נעצרה עם הטיקרים נשארת קפואה.
                      child: TooltipVisibility(
                        visible: section == current && task == null,
                        child: ExcludeFocus(
                          excluding: task != null,
                          child: _sectionWidget(context, section),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
          ],
        ),
        if (task != null)
          Positioned.fill(
            child: ColoredBox(
              key: ShellKeys.taskLayer,
              color: AppSurfaces.panelBackground(context),
              child: _taskView(task),
            ),
          ),
      ],
    );
  }

  late final Listenable _downloadProgress = Listenable.merge([
    _session.otzaria.progress,
    _session.library.progress,
    _session.plugins.progress,
    _session.defender.progress,
  ]);

  final _overallMeters = DownloadOverallMeters();

  /// אחד לכל הורדה רצה, לבית ולמסך ההורדה — כדי ששניהם יראו אותו אחוז.
  DownloadOverallMeter? get _downloadOverall {
    final tasks = _session.tasks;
    return _overallMeters.forRun(
      tasks.downloadTask?.phase == DownloadTaskPhase.running
          ? tasks.downloadRunId
          : null,
    );
  }

  double? _downloadOverallFraction() {
    final task = _session.tasks.downloadTask;
    final meter = _downloadOverall;
    if (task == null || meter == null) return null;
    return meter
        .measure(
          components: task.components,
          expectedBytes: task.expectedBytes,
          snapshot: _downloadSnapshot(),
        )
        .overall;
  }

  DownloadSnapshot _downloadSnapshot() {
    final s = _session;
    final running = s.runningDownloads;
    double? appFraction() {
      final received = s.otzaria.downloadReceived;
      final total = s.otzaria.downloadTotal;
      return received != null && total != null && total > 0
          ? received / total
          : null;
    }

    double? fractionOf(MirrorComponent c) => switch (c) {
          MirrorComponent.app => appFraction(),
          MirrorComponent.library => s.library.downloadProgress,
          MirrorComponent.plugins => s.plugins.syncProgress,
          MirrorComponent.defender => s.defender.downloadFraction,
        };
    // המהירות נמדדת על רכיב שמדווח בייטים; התוספים אינם מדווחים.
    final current = [
      MirrorComponent.library,
      MirrorComponent.app,
      MirrorComponent.plugins,
      MirrorComponent.defender,
    ].where(running.contains).firstOrNull;
    final others = {
      for (final c in running)
        if (c != current) c: fractionOf(c),
    };
    final stages = {
      for (final c in running)
        c: switch (c) {
          MirrorComponent.app => s.otzaria.downloadStage ?? '',
          MirrorComponent.library => [
              s.library.downloadStage,
              s.library.downloadCompanionStage,
            ].nonNulls.join('\n'),
          MirrorComponent.plugins =>
            s.plugins.status == PluginsModuleStatus.syncing
                ? s.plugins.syncMessage ?? ''
                : '',
          MirrorComponent.defender => s.defender.downloadStage ?? '',
        },
    };
    final finished = s.finishedDownloads;
    final probe = s.library.downloadSizeProbe;
    final defenderBytes = running.contains(MirrorComponent.defender) ||
            finished.contains(MirrorComponent.defender)
        ? s.defender.downloadRunBytes
        : null;
    switch (current) {
      case MirrorComponent.app:
        return DownloadSnapshot(
          current: MirrorComponent.app,
          libraryProbe: probe,
          received: s.otzaria.downloadReceived,
          total: s.otzaria.downloadTotal,
          fraction: appFraction(),
          others: others,
          finished: finished,
          defenderBytes: defenderBytes,
          stages: stages,
        );
      case MirrorComponent.library:
        return DownloadSnapshot(
          current: MirrorComponent.library,
          received: s.library.downloadReceivedBytes,
          total: s.library.downloadTotalBytes,
          fraction: s.library.downloadProgress,
          others: others,
          finished: finished,
          defenderBytes: defenderBytes,
          stages: stages,
          localWork: s.library.downloadLocalWork,
        );
      case MirrorComponent.plugins:
        return DownloadSnapshot(
          current: MirrorComponent.plugins,
          libraryProbe: probe,
          fraction: s.plugins.syncProgress,
          others: others,
          finished: finished,
          defenderBytes: defenderBytes,
          stages: stages,
        );
      case MirrorComponent.defender:
        return DownloadSnapshot(
          current: MirrorComponent.defender,
          fraction: s.defender.downloadFraction,
          others: others,
          finished: finished,
          defenderBytes: defenderBytes,
          stages: stages,
        );
      case null:
        return DownloadSnapshot(
          libraryProbe: probe,
          defenderBytes: defenderBytes,
          finished: finished,
        );
    }
  }

  void _dismissTask() => _session.tasks.dismiss();

  void _leaveTaskTo(ShellSection section) {
    _session.tasks.leaveTask();
    unawaited(_goTo(section));
  }

  Widget _taskView(ShellTask task) {
    final s = _session;
    switch (task) {
      case DownloadTask():
        final here = _hereItems;
        return DownloadTaskView(
          task: task,
          progress: _downloadProgress,
          snapshot: _downloadSnapshot,
          overall: _downloadOverall,
          cancelling: s.isCancellingDownload,
          canRemember: !s.saferMode.isLocked,
          done: DownloadDoneInfo(
            appVersion: s.otzaria.latestVersion == null
                ? null
                : displayVersion(s.otzaria.latestVersion!),
            libraryVersion: s.library.targetVersion,
            pluginCount:
                s.plugins.plugins.isEmpty ? null : s.plugins.plugins.length,
            offer: here.isEmpty || widget.readOnly
                ? DownloadHereOffer.none
                : s.otzaria.currentVersion == null
                    ? DownloadHereOffer.install
                    : DownloadHereOffer.update,
          ),
          actions: DownloadTaskActions(
            onAnswer: s.tasks.answer,
            onCancel: () => unawaited(s.cancelDownload()),
            onRetry: () => unawaited(s.downloadAll()),
            onHome: _dismissTask,
            onHere: _updateHere,
            onCancelPreparing: s.abandonPreparingDownload,
            onHide: s.tasks.hideDownload,
          ),
        );
      case UpdateHereTask():
        final failure = task.failure;
        final library = s.library;
        return UpdateHereTaskView(
          task: task,
          alongside: DefenderTaskCard(
            controller: s.defender,
            downloadPending:
                s.mirrorBeingWritten.contains(MirrorComponent.defender),
          ),
          libraryProgress: library.progress,
          librarySnapshot: () => LibraryApplySnapshot(
            fraction: library.applyProgress,
            stage: library.stageText,
          ),
          actions: UpdateHereActions(
            onRespond: s.tasks.respond,
            onStopWaiting: s.stopWaitingForSetup,
            onFinishWithoutWaiting: s.tasks.finishWithoutWaiting,
            onLaunch: () {
              _dismissTask();
              unawaited(s.launchOtzaria());
            },
            onHome: _dismissTask,
            onRetry: () => unawaited(s.retryUpdateHere()),
            onHide: () {
              s.tasks.hideUpdate();
              unawaited(_goTo(ShellSection.home));
            },
            // מצב התוכנה וההמשך שלה בבית — אין לה דף משלה.
            onOpenPage: (stage) => _leaveTaskTo(switch (stage) {
              GuidanceItem.library => ShellSection.library,
              GuidanceItem.app => ShellSection.home,
              GuidanceItem.plugins => ShellSection.plugins,
            }),
            onReindex: library.hasPendingReindex
                ? () => unawaited(s.deliverLibraryReindex())
                : null,
            // נגזר מהמצב הנוכחי: דגל הכשל לבדו היה משאיר כפתור ש-
            // restartElevated מתעלם ממנו.
            onRestartElevated:
                (failure?.needsElevation ?? false) && s.canRestartElevated
                    ? () => unawaited(s.restartElevated())
                    : null,
            onLibraryChanges: library.changesNotesApplied &&
                    library.changesNotes.isNotEmpty
                ? () => unawaited(showLibraryChangesDialog(context, library))
                : null,
          ),
        );
    }
  }
}
