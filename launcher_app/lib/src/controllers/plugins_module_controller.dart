import 'dart:async';
import 'dart:io';

import 'package:error_reports_manager/error_reports_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:library_manager/library_manager.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart'
    show OtzariaCapabilities, OtzariaDataRoot;
import 'package:plugins_manager/plugins_manager.dart';

import '../services/app_logger.dart';
import '../services/byte_size.dart';
import '../services/coalescing_loader.dart';
import '../services/failure_text.dart';
import '../services/known_plugins_store.dart';
import '../services/plugin_groups_store.dart';
import '../services/serial_queue.dart';
import '../services/storage_failure.dart';
import '../services/store_app_destination_store.dart';
import '../services/store_search.dart';
import 'dispose_guard.dart';
import 'progress_notifier.dart';

enum PluginsModuleStatus { idle, loading, ready, syncing, error }

typedef PluginsCatalogOnlineAnswers = ({
  PluginsOnlineStatus? status,
  String? checkError,
  DateTime? checkedAt,
  bool closedForShabbat,
});

typedef StoreAppOnlineAnswers = ({
  StoreAppRelease? release,
  String? checkError,
  DateTime? checkedAt,
});

/// סינון לפי יציבות: "ניסיוני" כולל גם את מה שהאתר מסמן כבטא.
enum PluginStatusFilter { all, stable, experimental }

/// סטטוס של גרסה שעוד לא יציבה. האתר שולח `beta`/`experimental`; השאר —
/// לחומרה. סטטוס לא מוכר אינו נספר כאן וגם לא כיציב: מופיע רק תחת "הכול".
bool isExperimentalPluginStatus(String status) => const {
      'beta',
      'experimental',
      'alpha',
      'rc',
      'preview',
    }.contains(status.toLowerCase());

/// סיכום "עדכון הכול": מה נשלח, מה נכשל ולמה, והאם נעצר באמצע.
typedef PluginUpdateAllOutcome = ({
  List<StorePlugin> sent,
  List<({StorePlugin plugin, String? error})> failed,
  bool stopped,
});

/// הבורר שליד החיפוש: הכול / מותקנים / לא מותקנים.
enum PluginInstallFilter { all, newOnes, installed, notInstalled, selected }

enum PluginSortMode { recommended, newest, updated }

(String, String, String) _pluginTimingParts(int bytes, Duration elapsed) {
  final seconds = elapsed.inMilliseconds / 1000;
  final rate =
      seconds > 0 && bytes > 0 ? ' (${formatRate(bytes / seconds)})' : '';
  return (formatBytes(bytes), seconds.toStringAsFixed(1), rate);
}

/// המרווח בין שתי מסירות רצופות של עדכוני תוספים.
///
/// כל מסירה היא `otzaria://plugin/install-local`. כשאוצריא סגורה, הראשונה
/// מפעילה אותה, ושנייה מוקדמת מדי הייתה פותחת מופע נוסף.
const Duration pluginUpdateDeliverySpacing = Duration(milliseconds: 1500);

class PluginsModuleController extends ChangeNotifier
    with DisposeGuard, ProgressNotifier {
  PluginsModuleController({
    required String mirrorRootDir,
    String? stateDir,
    String? prefsDir,
    this.groupsReadOnly = false,
    Future<String?> Function()? otzariaLaunchPath,
    Future<String?> Function(String dataRoot)? locatePluginsDb,
    this.mirroredAppVersions,
    this.installedAppVersion,
    this.ensureAppVersionsKnown,
    this.installWatchInterval = const Duration(seconds: 1),
    this.installWatchTimeout = const Duration(minutes: 5),
    this.installWatchLateInterval = const Duration(seconds: 20),
    this.installWatchMaxWait = const Duration(minutes: 30),
    this.isOtzariaRunning,
    http.Client? httpClient,
    PluginsManager? manager,
  })  : _manager = manager ??
            PluginsManager(
              resolveMirrorDir: () async => mirrorRootDir,
              otzariaLaunchPath: otzariaLaunchPath,
              locatePluginsDb: locatePluginsDb,
              httpClient: httpClient,
            ),
        mirrorDirs = PluginsManager.mirrorDirsIn(mirrorRootDir),
        _known = stateDir == null ? null : KnownPluginsStore(stateDir),
        _destination =
            stateDir == null ? null : StoreAppDestinationStore(stateDir),
        _groupsStore = prefsDir == null ? null : PluginGroupsStore(prefsDir);

  static Future<String?> locateOtzariaPluginsDb(String dataRoot) async {
    final settings = await const OtzariaSettingsReader().read(dataRoot);
    return locateUserStateDb(
      dataRoot: dataRoot,
      databasesPathSetting: settings?.databasesPath,
      libraryPathSetting: settings?.libraryPath,
      fileName: pluginsRegistryFileName,
    );
  }

  final PluginsManager _manager;

  final List<String> mirrorDirs;

  /// זיכרון "אילו תוספים כבר נראו כאן". `null` כשאין תיקיית כתיבה — אז אין
  /// הודעות על תוספים חדשים בכלל, ולא הודעה שחוזרת בכל הרצה.
  final KnownPluginsStore? _known;
  final StoreAppDestinationStore? _destination;
  final PluginGroupsStore? _groupsStore;
  final bool groupsReadOnly;
  final SerialQueue _groupEdits = SerialQueue();

  /// גרסאות אוצריא הנדרשות לתאימות התוספים בכונן ובמחשב הזה.
  /// **ההורדה** מביאה בילד תוסף לכל אחת מהן, כדי שהמחשב המנותק ימצא בילד
  /// שירוץ אצלו בכל אחד משני המקרים.
  final Future<List<String>> Function()? mirroredAppVersions;

  /// גרסת אוצריא שבמחשב **הזה**, ולפיה נבחר איזה בילד יוצג ויותקן.
  final Future<String?> Function()? installedAppVersion;

  /// ממתין לכך ששתי הקריאות שמעליי יידעו לענות. הן נשענות על הבדיקה
  /// המקומית של מודול התוכנה, שרצה בעלייה **במקביל** להצצה ברשת —
  /// ראו [_appVersions].
  final Future<void> Function()? ensureAppVersionsKnown;

  /// כל כמה זמן נסרקת תיקיית התוספים אחרי מסירה לאוצריא, ועד מתי. מוזרקים
  /// רק כדי שבדיקות לא יחכו בזמן אמת.
  final Duration installWatchInterval;
  final Duration installWatchTimeout;

  /// אחרי [installWatchTimeout], כל עוד אוצריא פתוחה, הסריקה ממשיכה בקצב הזה.
  final Duration installWatchLateInterval;

  /// תקרה מוחלטת מרגע המסירה, גם כשאוצריא נשארת פתוחה.
  final Duration installWatchMaxWait;

  /// בדיקת תהליך טרייה: אוצריא שנפתחה קר עשויה לסיים להתקין אחרי הפסק הזמן.
  final Future<bool> Function()? isOtzariaRunning;

  /// התשובה האחרונה של [installedAppVersion]. `null` = לא ידוע (אוצריא לא
  /// זוהתה), ואז אין מול מה לסנן והבילד החי הוא שנבחר.
  String? appVersion;

  PluginsModuleStatus status = PluginsModuleStatus.idle;
  String? errorMessage;

  List<StorePlugin> get plugins => _plugins;
  set plugins(List<StorePlugin> value) {
    _plugins = value;
    _searchTexts.clear();
    _invalidateDerived();
  }

  List<StorePlugin> _plugins = const [];

  /// קטגוריות החנות כפי שנאצרו באתר, בסדר שלו. ריק במראה ישנה.
  List<PluginStoreCategory> categories = const [];

  /// `manifestId -> גרסה מותקנת`. setter ולא שדה: הוא מאפס את מה שנגזר
  /// ממנו ([filtered], [updatablePlugins]…).
  Map<String, String> get installed => _installed;
  set installed(Map<String, String> value) {
    _installed = value;
    _invalidateDerived();
  }

  Map<String, String> _installed = const {};

  Set<String> get disabledInOtzaria => _disabled;
  Set<String> get developmentInOtzaria => _development;
  Set<String> _disabled = const {};
  Set<String> _development = const {};

  void _applyInstalledState(InstalledPluginsState state) {
    _disabled = state.disabled;
    _development = state.development;
    _scannedVersions = state.versions;
    final sourceChanged = state.source != _installedSource;
    _installedSource = state.source;
    installed = _withConfirmed(state.versions);
    if (sourceChanged && state.source.isNotEmpty) {
      AppLogger.maybeInstance?.info('גרסאות התוספים נקראו מ: ${state.source}');
    }
  }

  String _installedSource = '';
  Map<String, String> _scannedVersions = const {};

  /// גרסאות שאוצריא אישרה והסריקה עוד לא מראה, לפי מזהה מניפסט. תקפות רק מול
  /// אותו מקור סריקה, ועד שהוא מראה משהו אחר מ-`stale`.
  final Map<String, ({String source, String? stale, String version})>
      _confirmed = {};

  Map<String, String> _withConfirmed(Map<String, String> scanned) {
    _confirmed.removeWhere((id, entry) =>
        entry.source == _installedSource && scanned[id] != entry.stale);
    return {
      ...scanned,
      for (final entry in _confirmed.entries)
        if (entry.value.source == _installedSource)
          entry.key: entry.value.version,
    };
  }

  void _confirmInstalled(String manifestId, String version) {
    final stale = _scannedVersions[manifestId];
    if (stale == version) {
      _confirmed.remove(manifestId);
    } else {
      _confirmed[manifestId] =
          (source: _installedSource, stale: stale, version: version);
      AppLogger.maybeInstance?.info(
        'אוצריא אישרה את $manifestId $version והסריקה מראה $stale',
      );
    }
    installed = {...installed, manifestId: version};
  }

  DateTime? lastSync;

  /// סינון ההורדה שבכונן (`download_filter.json`). [plugins] כבר בלי מה שסונן.
  PluginDownloadFilter downloadFilter = PluginDownloadFilter.none;

  /// רשומות בקטלוג שאינן בכונן בגלל הסינון — לא מוצגות בחנות, רק נספרות.
  int hiddenByFilter = 0;

  /// תוספים חדשים שהסינון מחכה להחלטה עליהם, ועד אז אינם יורדים.
  List<StorePlugin> pendingFilterDecisions = const [];

  /// שורש קובצי החנות במראה — ממנו נבנים נתיבי התמונות המוחלטים.
  String? pluginsDir;

  // ── תוכנת החנות העצמאית ───────────────────────────────────────────────────

  /// קובץ ההרצה של תוכנת החנות שיושב במראה, או `null` כשעדיין לא הורד.
  /// נטען ב-[load] יחד עם הקטלוג, כדי שהכפתור יידע אם יש מה להעתיק.
  MirroredStoreApp? storeApp;

  /// יש גם תוכנה וגם תוספים — רק אז יש מה להעתיק.
  bool get canExportStoreApp => storeApp != null && plugins.isNotEmpty;

  /// התיקייה שאליה הועתקה החנות במחשב הזה, כל עוד החנות עדיין יושבת בה.
  String? rememberedStoreDir;
  String? _rememberedStoreTag;

  /// החנות שהועתקה קודם ישנה מזו שבמראה — אפשר לעדכן אותה במקום.
  bool get storeAppUpdatePending =>
      canExportStoreApp &&
      rememberedStoreDir != null &&
      _rememberedStoreTag != storeApp!.release.tagName;

  Future<void> _loadStoreDestination() async {
    rememberedStoreDir = null;
    final saved = await _destination?.load();
    // כונן רשת או נייד שנרדם לא יתקע את הטעינה.
    if (saved == null ||
        !await StoreAppExporter.hasExistingStore(saved.dir)
            .timeout(const Duration(seconds: 2), onTimeout: () => false)) {
      return;
    }
    rememberedStoreDir = saved.dir;
    _rememberedStoreTag = saved.tag;
  }

  /// הגרסה החדשה שהבדיקה הקלה מצאה, או `null` כשאין חדש. **היא לבדה
  /// מרשה להוריד** — ראו [syncStoreApp].
  StoreAppRelease? storeAppOnline;
  DateTime? storeAppCheckedAt;
  String? storeAppCheckError;

  /// `true` כשיש ברשת גרסה של תוכנת החנות שאינה במראה.
  bool get hasStoreAppOnlineUpdate => storeAppOnline != null;

  /// ההעתקה שרצה כרגע, לתצוגת ההתקדמות.
  String? exportMessage;
  double? exportProgress;
  bool isExporting = false;

  // ── סינון ─────────────────────────────────────────────────────────────────
  String search = '';

  /// ה-slug של שבב הקטגוריה שנבחר, או `null` ל"הכול".
  String? categoryFilter;

  /// החנות נפתחת על "הכול" — המשתמש בא לראות מה קיים, לא רק את היציב.
  PluginStatusFilter statusFilter = PluginStatusFilter.all;
  String? tagFilter;
  PluginInstallFilter installFilter = PluginInstallFilter.all;
  PluginSortMode sortMode = PluginSortMode.recommended;

  /// הלשונית הפתוחה. נפתחת על "תוספים", כפי שהוחלט בפורום.
  PluginStoreSection section = PluginStoreSection.verified;

  /// הקטלוג נושא את סימוני האמון של האתר. בלעדיהם (אתר ישן) אין לשוניות.
  bool get hasSections => _hasSections ??= hasTrustMarks(plugins);

  bool inActiveSection(StorePlugin plugin) =>
      !hasSections || plugin.section == section;

  /// העדכונים שבלשונית הפתוחה — "עדכון הכול" של החנות פועל רק עליהם.
  List<StorePlugin> get sectionUpdates =>
      updatablePlugins.where(inActiveSection).toList(growable: false);

  // ── בדיקה קלה ברשת ────────────────────────────────────────────────────────

  /// מה נמצא בחנות שברשת לעומת המראה, או `null` כשטרם נבדק בהרצה הזו.
  PluginsOnlineStatus? onlineStatus;
  String? onlineCheckError;
  DateTime? onlineCheckedAt;

  /// [onlineCheckError] הוא סגירת האתר בשבת — לא נבדק, אבל גם לא כשל.
  bool onlineClosedForShabbat = false;

  /// `true` כשיש בחנות תוסף חדש או גרסה חדשה שאינם במראה המקומית.
  ///
  /// **הקטלוג בלבד** — [hasOnlineUpdate] מוסיף לו את תוכנת החנות. השניים
  /// נפרדים כי הם מדלגים בנפרד ב-`downloadAll`: סנכרון הקטלוג הוא עשרות
  /// קריאות לאתר, והורדת התוכנה היא קובץ אחד מגיטהאב.
  bool get hasCatalogOnlineUpdate => onlineStatus?.hasUpdates ?? false;

  /// `true` כשמשהו בחנות התחדש ברשת — הקטלוג או תוכנת החנות. זה מה שדף
  /// הבית קורא: בלי תוכנת החנות כאן, גרסה חדשה שלה לא הייתה מציגה בכלל
  /// את כפתור ההורדה.
  bool get hasOnlineUpdate => hasCatalogOnlineUpdate || hasStoreAppOnlineUpdate;

  PluginsCatalogOnlineAnswers get catalogOnlineAnswers => (
        status: onlineStatus,
        checkError: onlineCheckError,
        checkedAt: onlineCheckedAt,
        closedForShabbat: onlineClosedForShabbat,
      );

  void restoreCatalogOnlineAnswers(PluginsCatalogOnlineAnswers answers) {
    onlineStatus = answers.status;
    onlineCheckError = answers.checkError;
    onlineCheckedAt = answers.checkedAt;
    onlineClosedForShabbat = answers.closedForShabbat;
    notifyListeners();
  }

  StoreAppOnlineAnswers get storeAppOnlineAnswers => (
        release: storeAppOnline,
        checkError: storeAppCheckError,
        checkedAt: storeAppCheckedAt,
      );

  void restoreStoreAppOnlineAnswers(StoreAppOnlineAnswers answers) {
    storeAppOnline = answers.release;
    storeAppCheckError = answers.checkError;
    storeAppCheckedAt = answers.checkedAt;
    notifyListeners();
  }

  // ── סנכרון ────────────────────────────────────────────────────────────────

  /// מה הסנכרון האחרון באמת עשה (כמה ירדו, כמה דולגו), או `null` לפני
  /// שרץ אחד בהרצה הזו.
  PluginSyncOutcome? lastSyncOutcome;

  String? shabbatNotice;

  /// סנכרון שההורדה ביקשה ונדחה — כשל של הרכיב, לא שגיאה בכרטיס של החנות.
  String? syncRefusal;

  bool get lastSyncFailed =>
      errorMessage != null ||
      syncRefusal != null ||
      shabbatNotice != null ||
      storageFull ||
      (lastSyncOutcome?.hasFailures ?? false);

  /// החריג שהפיל את הסנכרון האחרון, או כשל הכתיבה של תוכנת החנות (שאינו קטלני
  /// אבל אומר שהכונן מלא). מתאפסים בתחילת כל אחד מהם.
  Object? syncCause;
  Object? storeAppCause;
  StorageFullException? get storageFailure =>
      findStorageFull(syncCause) ?? findStorageFull(storeAppCause);
  bool get storageFull => storageFailure != null;

  String? syncMessage;
  double? syncProgress;
  final List<String> syncWarnings = [];

  /// הטעינה שרצה כרגע, אם רצה — [refreshInstalled] ממתינה לה במקום לדלג
  /// עליה: בעלייה שתיהן יוצאות לדרך כמעט יחד.
  Future<void>? _loading;

  /// טוען את הקטלוג המקומי וסורק את התוספים המותקנים. ללא רשת.
  Future<void> load() => _loading = _load();

  Future<void> _load() async {
    status = PluginsModuleStatus.loading;
    errorMessage = null;
    notifyListeners();

    try {
      // ההמתנה לבדיקה המקומית קודמת לכול: לפניה נתיב ההתקנה אינו ידוע והסריקה
      // מסתכלת בתיקיית ברירת המחדל, וגרסת אוצריא ריקה מכשירה **כל** בילד
      // שבמראה — כולל זה שירד עבור הגרסה השנייה שהכונן נושא. משם "יש עדכון"
      // על תוסף שכבר עדכני, ורשימה שמתהפכת כשהזיהוי מגיע. ראו [_appVersions].
      await ensureAppVersionsKnown?.call();
      // לפני הקטלוג: הגרסה היא שקובעת איזה בילד כל תוסף מציג, והנגזרות
      // למטה מחושבות מיד אחרי ההצבה של `installed`.
      appVersion = await installedAppVersion?.call();
      final snapshot = await _manager.load();
      final all = snapshot.catalog.plugins;
      PluginDownloadFilter filter;
      try {
        filter = await _manager.loadDownloadFilter();
      } on FileSystemException catch (e) {
        // רק "ממתינים לבחירה" תלוי בקובץ; ההסתרה עצמה כתובה בקטלוג.
        filter = PluginDownloadFilter.none;
        AppLogger.instance.info('קריאת סינון התוספים נכשלה: $e');
      }
      plugins = [
        for (final plugin in all)
          if (!plugin.filteredOut) plugin,
      ];
      downloadFilter = filter;
      hiddenByFilter = all.length - plugins.length;
      pendingFilterDecisions = [
        for (final plugin in all)
          if (plugin.filteredOut &&
              filter.decide(plugin.id, plugin.categorySlugs) ==
                  PluginDownloadDecision.undecided)
            plugin,
      ];
      categories = snapshot.catalog.categories;
      lastSync = snapshot.catalog.lastSync;
      _applyInstalledState(
        InstalledPluginsState(
          versions: snapshot.installed,
          disabled: snapshot.disabled,
          development: snapshot.development,
          source: snapshot.installedSource,
        ),
      );
      pluginsDir = snapshot.pluginsDir;
      storeApp = await _manager.loadStoreApp();
      await _loadStoreDestination();
      await _loadKnown();
      await _loadGroups();
      // קטגוריה או תגית שנעלמו מהחנות לא נשארות בחורה.
      if (categoryFilter case final slug? when categoryBySlug(slug) == null) {
        categoryFilter = null;
      }
      if (installFilter == PluginInstallFilter.selected && selectedCount == 0) {
        installFilter = PluginInstallFilter.all;
      }
      _invalidateDerived();
      if (tagFilter case final tag? when !allTags.contains(tag)) {
        tagFilter = null;
        _invalidateDerived();
      }
      status = PluginsModuleStatus.ready;
    } catch (e, st) {
      status = PluginsModuleStatus.error;
      errorMessage = describeFailure(e);
      AppLogger.instance.error('טעינת קטלוג התוספים נכשלה', e, st);
    }
    notifyListeners();
  }

  late final CoalescingLoader _installedScan = CoalescingLoader(
    _refreshInstalled,
    isActive: () => !_installDone.isClosed,
  );

  Future<void> refreshInstalled() => _installedScan.run();

  Future<void> refreshAppVersion() async {
    final resolve = installedAppVersion;
    if (resolve == null) return;
    final version = await resolve();
    if (isDisposed || version == appVersion) return;
    appVersion = version;
    _invalidateDerived();
    notifyListeners();
  }

  Future<void> _refreshInstalled() async {
    await _loading;
    if (status != PluginsModuleStatus.ready) return;

    try {
      await refreshAppVersion();
      if (isDisposed) return;
      final open = await _otzariaOpenPastDeadline();
      if (isDisposed) return;
      // לפני הסריקה: כך סריקה תקינה כבר כוללת את מה שהדוח מאשר.
      final reports = await _installReports();
      if (isDisposed) return;
      final scanned = await _manager.scanInstalled();
      if (isDisposed) return;
      _scannedVersions = scanned.versions;
      // המקור נבדק ראשון: סריקה ממקור אחר לא אמורה לבטל אישורים.
      if (_installedSource != scanned.source ||
          !mapEquals(installed, _withConfirmed(scanned.versions)) ||
          !setEquals(_disabled, scanned.disabled) ||
          !setEquals(_development, scanned.development)) {
        _applyInstalledState(scanned);
        _invalidateDerived();
        notifyListeners();
      }
      _settleInstallWatch(installed, reports: reports, otzariaOpen: open);
    } catch (e, st) {
      AppLogger.instance.error('סריקת התוספים המותקנים נכשלה', e, st);
    }
  }

  // ── המתנה להתקנה שנמסרה לאוצריא ───────────────────────────────────────────
  // ההתקנה עצמה קורית בחלון של אוצריא, ולכן הרגע שבו היא נגמרה מגיע אלינו
  // רק מהדיסק: תיקיית ההתקנה נסרקת שוב ושוב עד שהגרסה שם משתנה. בלי זה
  // המשתמש היה צריך ללחוץ "בדיקה מחדש" כדי לראות מה כבר עודכן.

  /// תוספים שנמסרו לאוצריא וטרם אושרו בסריקה, לפי `id` של התוסף בחנות.
  final Map<String, _PendingInstall> _pendingInstalls = {};
  final _installResults = PluginInstallResultsReader();
  Timer? _installWatch;

  /// שמות התוספים שאוצריא סיימה להתקין. `AppSession` מאזין ומציג הודעה —
  /// גם כשהמשתמש כבר עבר ממסך החנות למסך אחר.
  final StreamController<String> _installDone =
      StreamController<String>.broadcast();
  Stream<String> get installCompletions => _installDone.stream;

  final StreamController<({String name, PluginInstallReport report})>
      _installRejected = StreamController.broadcast();
  Stream<({String name, PluginInstallReport report})> get installRejections =>
      _installRejected.stream;

  /// האם ממתינים כרגע לאוצריא שתסיים התקנה כלשהי.
  bool get isAwaitingInstall => _pendingInstalls.isNotEmpty;

  /// בחלון ההתחלתי בלבד: אחריו ההמתנה נמשכת ברקע והכרטיס חוזר לפעולה.
  bool get isInInstallWindow {
    final now = DateTime.now();
    return _pendingInstalls.values.any((p) => now.isBefore(p.deadline));
  }

  bool isAwaitingInstallOf(StorePlugin plugin) {
    final pending = _pendingInstalls[plugin.id];
    return pending != null && DateTime.now().isBefore(pending.deadline);
  }

  final Set<String> _windowClosedNotified = {};

  /// מתחיל להמתין להתקנה של [plugin] באוצריא. ציבורי כדי שבדיקות יוכלו
  /// להריץ את ההמתנה בלי למסור URL למערכת ההפעלה.
  void watchForInstall(
    StorePlugin plugin, {
    String? deliveredPath,
    DateTime? handedOffAt,
  }) {
    final manifestId = plugin.manifestId;
    // בלי מזהה מניפסט אין מה לזהות בסריקה — התוסף לא ייספר כמותקן ממילא.
    if (manifestId == null) return;

    _pendingInstalls[plugin.id] = _PendingInstall(
      name: plugin.name,
      manifestId: manifestId,
      versionBefore: installed[manifestId],
      deadline: DateTime.now().add(installWatchTimeout),
      hardDeadline: (handedOffAt ?? DateTime.now()).add(installWatchMaxWait),
      deliveredPath: deliveredPath,
      handedOffAt: handedOffAt ?? DateTime.now(),
    );
    _windowClosedNotified.remove(plugin.id);
    _installWatch ??= Timer.periodic(installWatchInterval, _tick);
    notifyListeners();
  }

  DateTime? _lastLateScan;

  void _tick(Timer _) {
    final now = DateTime.now();
    var windowClosed = false;
    for (final entry in _pendingInstalls.entries) {
      if (!now.isBefore(entry.value.deadline) &&
          _windowClosedNotified.add(entry.key)) {
        windowClosed = true;
      }
    }
    if (windowClosed) notifyListeners();
    // אחרי המועד הסריקה מתדללת: היא רצה רק כל עוד אוצריא פתוחה.
    if (_pendingInstalls.values.every((p) => !now.isBefore(p.deadline))) {
      final last = _lastLateScan;
      if (last != null && now.difference(last) < installWatchLateInterval) {
        return;
      }
      _lastLateScan = now;
    }
    // חנות שאינה מוכנה (טעינה / סנכרון / שגיאה) לא נסרקת, אבל המועד שעבר
    // חייב לסגור את ההמתנה גם אז — אחרת הטיימר רץ עד סוף ההרצה.
    if (status == PluginsModuleStatus.ready) {
      unawaited(refreshInstalled());
    } else {
      unawaited(_settleWithoutScan());
    }
  }

  Future<void> _settleWithoutScan() async {
    final open = await _otzariaOpenPastDeadline();
    if (isDisposed) return;
    _settleInstallWatch(installed, otzariaOpen: open);
  }

  /// סוגר את מה שהסריקה הוכיחה: גרסה שהשתנתה = ההתקנה הסתיימה, ומועד
  /// שעבר = הפסקנו לחכות (המשתמש ביטל בחלון של אוצריא, או שלא סיים).
  Future<Map<String, PluginInstallReport>> _installReports() async {
    final watched = {
      for (final entry in _pendingInstalls.entries)
        if (entry.value.deliveredPath != null) entry.key: entry.value,
    };
    if (watched.isEmpty) {
      _installResults.clear();
      return const {};
    }
    final root = await _manager.otzariaDataRoot();
    if (root == null) {
      _installResults.clear();
      return const {};
    }
    final capabilities = await OtzariaCapabilities.read(root);
    if ((capabilities?.pluginInstallResults ?? 0) < 1) {
      _installResults.clear();
      return const {};
    }
    final reports = await _installResults.read(root);
    return {
      for (final entry in watched.entries)
        if (reports.latestFor(
          entry.value.deliveredPath!,
          entry.value.handedOffAt,
        )
            case final report?)
          entry.key: report,
    };
  }

  Future<bool> _otzariaOpenPastDeadline() async {
    final probe = isOtzariaRunning;
    final now = DateTime.now();
    if (probe == null) return false;
    if (_pendingInstalls.values.every((p) => now.isBefore(p.deadline))) {
      return true;
    }
    try {
      return await probe();
    } catch (_) {
      return false;
    }
  }

  void _settleInstallWatch(
    Map<String, String> scanned, {
    Map<String, PluginInstallReport> reports = const {},
    bool otzariaOpen = false,
  }) {
    if (_pendingInstalls.isEmpty) return;

    final now = DateTime.now();
    final countBefore = _pendingInstalls.length;
    final done = <String>[];
    final rejected = <({String name, PluginInstallReport report})>[];
    _pendingInstalls.removeWhere((id, pending) {
      final report = reports[id];
      if (report != null) {
        if (report.succeeded) {
          done.add(pending.name);
          if (report.version case final version?) {
            _confirmInstalled(pending.manifestId, version);
          }
        } else {
          rejected.add((name: pending.name, report: report));
        }
        return true;
      }
      if (scanned[pending.manifestId] != pending.versionBefore) {
        done.add(pending.name);
        return true;
      }
      if (!now.isBefore(pending.hardDeadline)) return true;
      return !now.isBefore(pending.deadline) && !otzariaOpen;
    });

    if (_pendingInstalls.length == countBefore) return; // עוד מחכים

    if (_pendingInstalls.isEmpty) {
      _installWatch?.cancel();
      _installWatch = null;
      _installResults.clear();
    }
    // גם פסק זמן משנה את מצב השורה בדיאלוג, והסריקה עצמה לא בהכרח תודיע.
    notifyListeners();
    for (final name in done) {
      AppLogger.instance.info('אוצריא סיימה להתקין את $name');
      if (!_installDone.isClosed) _installDone.add(name);
    }
    for (final entry in rejected) {
      AppLogger.instance.info(
        'אוצריא לא התקינה את ${entry.name}: ${entry.report.outcome}'
        '${entry.report.message == null ? '' : ' (${entry.report.message})'}',
      );
      if (!_installRejected.isClosed) _installRejected.add(entry);
    }
  }

  /// שואל את האתר אם יש תוסף חדש או גרסה חדשה — **בקשה קלה אחת**, בלי
  /// להוריד קובץ. כשל (בעיקר "אין רשת") הוא מצב תקין ונשמר ב-
  /// [onlineCheckError], בדיוק כמו בשאר המודולים.
  /// שתי בקשות קלות לשני שרתים שונים — הקטלוג מ-otzaria.org ותוכנת החנות
  /// מגיטהאב. במקביל, ועם דיווח כשל נפרד: אתר שאינו עונה אינו אומר דבר על
  /// הזמינות של השני, ודגל כשל משותף היה מבטל את הדילוג של שניהם.
  Future<void> checkOnline() async {
    // הכשל הקודם נשאר עד התשובה החדשה — ראו `LibraryModuleController.checkOnline`.
    notifyListeners();

    // אותן גרסאות שהסנכרון יקבל — אחרת ההצצה מדווחת על עדכון שההורדה
    // לא תביא, או שותקת על אחד שכן.
    final appVersions = await _appVersions();
    await Future.wait([_peekCatalog(appVersions), _peekStoreApp()]);
    notifyListeners();
  }

  Future<void> _peekCatalog(List<String> appVersions) async {
    try {
      onlineStatus = await _manager.peekOnlineUpdates(appVersions: appVersions);
      onlineCheckError = null;
      onlineClosedForShabbat = false;
    } on PluginStoreShabbatException catch (e) {
      onlineStatus = null;
      onlineCheckError = e.message;
      onlineClosedForShabbat = true;
      AppLogger.instance.info('בדיקת עדכונים ברשת (תוספים): האתר סגור בשבת');
    } catch (e) {
      onlineStatus = null;
      onlineCheckError = e.toString();
      onlineClosedForShabbat = false;
      // ראו `LibraryModuleController.checkOnline` — בלי stack trace בכוונה.
      AppLogger.instance.info('בדיקת עדכונים ברשת (תוספים) לא הצליחה: $e');
    }
    onlineCheckedAt = DateTime.now();
  }

  Future<void> _peekStoreApp() async {
    try {
      storeAppOnline = await _manager.peekStoreApp();
      storeAppCheckError = null;
    } catch (e) {
      storeAppOnline = null;
      storeAppCheckError = e.toString();
      AppLogger.instance.info('בדיקת גרסת תוכנת החנות לא הצליחה: $e');
    }
    storeAppCheckedAt = DateTime.now();
  }

  /// מסנכרן את הקטלוג והקבצים מהאתר אל המראה. דורש אינטרנט. `false` —
  /// נדחה, ראו [syncBlockedReason]; סנכרון שכבר רץ מצורף ואינו נדחה.
  ///
  /// [isCancelled] נבדק בין תוסף לתוסף (הקבצים עצמם קטנים) — ראו
  /// `PluginMirrorSync.sync`.
  Future<bool> sync({
    bool Function()? isCancelled,
    bool forDownload = false,
  }) {
    if (_syncRun case final running?) return running;
    if (syncBlockedReason(forDownload: forDownload) case final reason?) {
      // בהורדה — כשל רגיל של הרכיב (`lastSyncFailed`), לא חריג שמפיל את הזרימה.
      if (forDownload) {
        syncRefusal = reason;
        notifyListeners();
      }
      return Future.value(false);
    }
    return _syncRun =
        _sync(isCancelled: isCancelled).then((_) => true).whenComplete(() {
      _syncRun = null;
      if (!_installDone.isClosed) notifyListeners();
    });
  }

  /// למה סנכרון לא יתחיל עכשיו, או `null`. [forDownload] — ההורדה הכוללת
  /// מבקשת, והמראה כבר שמורה לה.
  String? syncBlockedReason({bool forDownload = false}) {
    // "עדכון הכול" משחרר את המראה בין מסירה למסירה, אבל עוד לא סיים.
    final busy = isReadingMirror ||
        _applyingFilter ||
        isUpdatingAll ||
        (!forDownload && (syncBlockedElsewhere?.call() ?? false));
    return busy ? AppL10n.strings.plugins.syncBlockedSnack : null;
  }

  /// הסנכרון העצמאי מחליף קבצים במראה ובוחר גרסאות לפי המתקין שבה —
  /// `AppSession` עונה כאן אם הורדה או "עדכון כאן" אוחזים בהם.
  bool Function()? syncBlockedElsewhere;

  /// הורדה, ניקוי או החזרה לאחור כותבים עכשיו את מראה התוספים.
  bool Function()? mirrorWrittenElsewhere;
  Future<bool>? _syncRun;

  bool get isSyncing => _syncRun != null;

  Future<void> _sync({bool Function()? isCancelled}) async {
    status = PluginsModuleStatus.syncing;
    syncRefusal = null;
    errorMessage = null;
    shabbatNotice = null;
    lastSyncOutcome = null;
    syncCause = null;
    storeAppCause = null;
    syncMessage = AppL10n.strings.plugins.syncingOverlayStarting;
    syncProgress = null;
    syncWarnings.clear();
    await Future<void>.value();
    notifyListeners();

    final clock = Stopwatch()..start();
    var syncedBytes = 0;
    try {
      final appVersions = await _appVersions();
      final outcome = await _manager.sync(
        appVersions: appVersions,
        isCancelled: isCancelled,
        onProgress: (progress) {
          if (progress.phase == PluginSyncPhase.pluginFinished) {
            syncedBytes += progress.bytes ?? 0;
            final (size, seconds, rate) = _pluginTimingParts(
              progress.bytes ?? 0,
              progress.elapsed ?? Duration.zero,
            );
            AppLogger.instance.info(
              'תוסף ${progress.message}: $size ב־$seconds שנ׳$rate',
            );
            return;
          }
          syncMessage = progress.message;
          if (progress.phase == PluginSyncPhase.plugin &&
              progress.current != null) {
            AppLogger.instance.info(progress.message);
          }
          if (progress.phase == PluginSyncPhase.warning) {
            syncWarnings.add(progress.message);
          } else if (progress.phase == PluginSyncPhase.serviceDownload ||
              progress.fraction != null) {
            syncProgress = progress.fraction;
          }
          // הסנכרון מדווח פעמים רבות בשנייה (נכס אחר נכס) — מדולל, כמו
          // שאר מדי ההתקדמות.
          notifyProgress();
        },
      );
      lastSyncOutcome = outcome;
      syncCause = outcome.storageFailure;
      final (size, seconds, rate) =
          _pluginTimingParts(syncedBytes, clock.elapsed);
      final warnings =
          syncWarnings.isEmpty ? '' : ':\n${syncWarnings.join('\n')}';
      if (outcome.serviceInstallersFetched > 0) {
        AppLogger.instance
            .info('מתקיני שירות שירדו: ${outcome.serviceInstallersFetched}');
      }
      AppLogger.instance.info(
        'סנכרון התוספים: ${outcome.fetched} ירדו, ${outcome.skipped} דולגו, ${syncWarnings.length} אזהרות, $size ב־$seconds שנ׳$rate$warnings',
      );
      // ליומן בלבד: הבחירה עצמה שקופה למשתמש, אבל "למה התוסף הזה לא על
      // הכונן" חייב להיות ניתן לענות עליו.
      if (outcome.versionMismatches.isNotEmpty) {
        AppLogger.instance.warn(
          'גרסת המניפסט שונה מזו שבאתר: '
          '${outcome.versionMismatches.join(', ')}',
        );
      }
      if (outcome.filteredOut.isNotEmpty) {
        AppLogger.instance.info(
          'תוספים שלא ירדו בגלל הסינון: ${outcome.filteredOut.length}',
        );
      }
      if (outcome.incompatible.isNotEmpty) {
        AppLogger.instance.info(
          'תוספים בלי גרסה שתואמת לאוצריא שבכונן: '
          '${outcome.incompatible.join(', ')}',
        );
      }
      final cancelled = outcome.cancelled || (isCancelled?.call() ?? false);
      if (!outcome.provesMissingContent && !cancelled) {
        onlineStatus = PluginsOnlineStatus.empty;
        onlineCheckedAt = DateTime.now();
        onlineCheckError = null;
        onlineClosedForShabbat = false;
      } else if (!cancelled &&
          !outcome.hasStorageFailure &&
          outcome.pendingPlugins.isNotEmpty) {
        _applyRecount(PluginsOnlineStatus(
          missingPlugins: outcome.pendingPlugins.values.toList(),
          totalOnline: outcome.catalog.plugins.length,
        ));
      } else if (!hasCatalogOnlineUpdate) {
        onlineStatus = null;
        onlineCheckedAt = null;
      } else if (!cancelled && outcome.hasStorageFailure) {
        // A full drive stops early, so the failures omit work never attempted.
        await _recountAfterPartialSync(appVersions, isCancelled);
      }
      await load();
    } on PluginStoreShabbatException catch (e) {
      shabbatNotice = e.message;
      AppLogger.instance.info('סנכרון חנות התוספים נדחה: האתר סגור בשבת');
      await load();
    } catch (e, st) {
      status = PluginsModuleStatus.error;
      errorMessage = describeFailure(e);
      syncCause = e;
      if (!hasCatalogOnlineUpdate) {
        onlineStatus = null;
        onlineCheckedAt = null;
      }
      AppLogger.instance.error('סנכרון חנות התוספים נכשל', e, st);
      notifyListeners();
    }
  }

  /// סופר גם עבודה שסנכרון שנעצר לא הגיע אליה.
  Future<void> _recountAfterPartialSync(
    List<String> appVersions,
    bool Function()? isCancelled,
  ) async {
    final PluginsOnlineStatus remaining;
    try {
      remaining = await _manager.peekOnlineUpdates(appVersions: appVersions);
    } catch (e) {
      AppLogger.instance.info('ספירת התוספים שנותרו לא הצליחה: $e');
      return;
    }
    if (isCancelled?.call() ?? false) return;
    _applyRecount(remaining);
  }

  void _applyRecount(PluginsOnlineStatus remaining) {
    // An empty recount cannot prove work skipped after a storage failure finished.
    onlineStatus = remaining.hasUpdates ? remaining : null;
    onlineCheckedAt = remaining.hasUpdates ? DateTime.now() : null;
    onlineCheckError = null;
    onlineClosedForShabbat = false;
  }

  /// מוריד את תוכנת החנות — **אך ורק** כשהבדיקה הקלה מצאה גרסה חדשה. בלי
  /// [storeAppOnline] אין כאן שום פנייה לרשת: הורדה שלא התחדש בה דבר אינה
  /// נוגעת בגיטהאב בכלל.
  ///
  /// **לעולם אינו קטלני** — הוא נוסע בצד של הורדת התוספים, וכשל שלו אינו
  /// סיבה לסמן הורדה שהצליחה ככושלת: הכפתור פשוט יישאר על הגרסה הקודמת עד
  /// ההורדה הבאה. כמו מבנה החנות (`syncStructureFailed`), האזהרה ליומן.
  Future<void> syncStoreApp() async {
    syncCause = null;
    storeAppCause = null;
    final release = storeAppOnline;
    if (release == null) return;

    try {
      storeApp = await _manager.syncStoreApp(release);
      AppLogger.instance.info('תוכנת החנות ירדה: ${release.tagName}');
      // ירדה — ולכן התשובה הישנה של הבדיקה כבר אינה מתארת את המראה.
      storeAppOnline = null;
      storeAppCheckedAt = DateTime.now();
      storeAppCheckError = null;
    } catch (e) {
      if (isStorageFull(e)) storeAppCause = e;
      AppLogger.instance.info('הורדת תוכנת החנות לא הצליחה: $e');
    }
    notifyListeners();
  }

  /// מעתיק את תוכנת החנות ואת כל התוספים שבמראה ליעד שהמשתמש בחר. **בלי
  /// רשת.** זורק בכישלון; המסך הוא שמציג את ההודעה.
  Future<StoreAppExportOutcome> exportStoreApp(String destinationDir) {
    if (_exportRun == null) {
      // מסירה ברקע ("עדכון כאן" שהסתיים מוקדם) הייתה נכשלת מכאן והלאה.
      final reason = mirrorReadBlockedReason ??
          (_delivering.isNotEmpty || isDeliveryRunActive
              ? AppL10n.strings.plugins.actionsBlockedDelivering
              : null);
      if (reason != null) return Future.error(PluginMirrorBusy(reason));
    }
    return _exportRun ??=
        _exportStoreApp(destinationDir).whenComplete(() => _exportRun = null);
  }

  Future<StoreAppExportOutcome>? _exportRun;

  Future<StoreAppExportOutcome> _exportStoreApp(String destinationDir) async {
    isExporting = true;
    exportMessage = AppL10n.strings.pluginsDomain.exportPreparing;
    exportProgress = null;
    notifyListeners();

    try {
      final outcome = await _manager.exportStoreApp(
        destinationDir,
        onProgress: (progress) {
          exportMessage = progress.message;
          exportProgress = progress.fraction;
          // תוסף אחר תוסף — מדולל כמו שאר מדי ההתקדמות.
          notifyProgress();
        },
      );
      final tag = storeApp?.release.tagName;
      if (tag != null) {
        await _destination?.record(dir: destinationDir, tag: tag);
        rememberedStoreDir = destinationDir;
        _rememberedStoreTag = tag;
      }
      return outcome;
    } finally {
      isExporting = false;
      exportMessage = null;
      exportProgress = null;
      notifyListeners();
    }
  }

  /// הגרסאות שההורדה וההצצה מסננות לפיהן: מה שיושב במראת התוכנה, ואיתן
  /// הגרסה שמותקנת כאן בפועל — מחשב שנשאר על גרסה ישנה יותר מזו שבכונן
  /// צריך גם הוא בילד שירוץ אצלו. רשימה ריקה = אין מול מה לסנן.
  ///
  /// **ממתין תחילה לבדיקה המקומית**: רשימה ריקה מפני שהיא עוד לא הספיקה
  /// אינה "אין מול מה לסנן" אלא תשובה שגויה — ההצצה הייתה שואלת על הבילד
  /// החי, מדווחת "חסר" על מה שאינו תואם לכונן, וההורדה שאחריה לא הייתה
  /// מביאה דבר. כך הנדנוד חוזר אחרי כל הורדה.
  Future<List<String>> _appVersions() async {
    await ensureAppVersionsKnown?.call();
    final installedVersion = await installedAppVersion?.call();
    final versions = <String>{
      ...?await mirroredAppVersions?.call(),
      if (installedVersion != null) installedVersion,
    };
    return versions.where((v) => v.isNotEmpty).toList(growable: false);
  }

  // ── סינון ההורדה ──────────────────────────────────────────────────────────

  /// הרשימה החיה מהאתר למסך הבחירה. **רשת**, בלי לכתוב דבר; זורק כשאין.
  Future<PluginSelectionSnapshot> fetchSelection() => _manager.fetchSelection();

  /// מה ש-[next] ימחק מהכונן — לאישור לפני השמירה.
  Future<PluginFilterImpact> downloadFilterImpact(PluginDownloadFilter next) =>
      _manager.downloadFilterImpact(next);

  bool _applyingFilter = false;
  bool get isApplyingFilter => _applyingFilter;

  /// למה אי אפשר לשנות את הסינון עכשיו, או `null`: השינוי מוחק קבצים מהמראה.
  String? get filterChangeBlockedReason {
    final busy = isSyncing ||
        _applyingFilter ||
        isReadingMirror ||
        isUpdatingAll ||
        (mirrorWrittenElsewhere?.call() ?? false) ||
        (syncBlockedElsewhere?.call() ?? false);
    return busy ? AppL10n.strings.pluginFilter.busy : null;
  }

  /// שומר את [next] בכונן ומוחק את מה שאינו נבחר. זורק [PluginMirrorBusy]
  /// כשפעולה אחרת אוחזת במראה.
  Future<PluginFilterImpact> applyDownloadFilter(
    PluginDownloadFilter next, {
    Set<String>? confirmedRemovals,
  }) async {
    if (filterChangeBlockedReason case final reason?) {
      throw PluginMirrorBusy(reason);
    }
    _applyingFilter = true;
    notifyListeners();
    final PluginFilterImpact impact;
    try {
      try {
        impact = await _manager.applyDownloadFilter(
          next,
          confirmedRemovals: confirmedRemovals,
        );
      } on PluginFilterImpactChanged {
        // סנכרון שינה את הכונן בזמן האישור: המחיקה כבר אינה זו שאושרה.
        throw PluginMirrorBusy(AppL10n.strings.pluginFilter.busy);
      }
      final removed = impact.removed.length;
      final freed = formatBytes(impact.totalBytes);
      if (next.isActive) {
        AppLogger.instance.info('סינון התוספים נשמר; נמחקו $removed ($freed)');
      } else {
        AppLogger.instance.info('סינון התוספים בוטל; נמחקו $removed ($freed)');
      }
    } finally {
      _applyingFilter = false;
      if (!isDisposed) notifyListeners();
    }
    if (isDisposed) return impact;
    await load();
    // תשובת הבדיקה הקודמת מנתה תוספים שהוחרגו עכשיו, או לא מנתה שנבחרו.
    if (!isDisposed) unawaited(_recheckCatalog());
    return impact;
  }

  Future<void> _recheckCatalog() async {
    try {
      await _peekCatalog(await _appVersions());
      if (!isDisposed) notifyListeners();
    } catch (e) {
      AppLogger.instance.info('בדיקת הקטלוג אחרי שינוי הסינון לא הצליחה: $e');
    }
  }

  // ── פעולות על תוסף בודד ───────────────────────────────────────────────────

  StorePlugin? byId(String id) => _pluginsById[id];

  PluginInstallStatus statusOf(StorePlugin plugin) => plugin.statusAgainst(
        installed,
        appVersion: appVersion,
        development: _development,
      );

  bool isDisabledInOtzaria(StorePlugin plugin) =>
      _disabled.contains(plugin.manifestId);

  bool isDevelopmentInOtzaria(StorePlugin plugin) =>
      _development.contains(plugin.manifestId);

  /// הגרסה המותקנת של התוסף, או null אם אינו מותקן.
  String? installedVersionOf(StorePlugin plugin) =>
      plugin.manifestId == null ? null : installed[plugin.manifestId];

  /// הבילד שיותקן במחשב הזה — לא בהכרח האחרון שפורסם. `null` = אין בילד
  /// שתואם לגרסת אוצריא שכאן.
  PluginVersionEntry? targetOf(StorePlugin plugin) =>
      plugin.installTarget(appVersion);

  /// מספר הגרסה להצגה: של הבילד שיותקן, ובחוסר — של החי בקטלוג.
  String versionOf(StorePlugin plugin) =>
      targetOf(plugin)?.version ?? plugin.version;

  /// האם הקובץ של הבילד שיותקן בכלל ירד למראה.
  bool hasFileFor(StorePlugin plugin) =>
      plugin.localFileFor(targetOf(plugin)?.version) != null;

  Map<String, dynamic> get diagnostics => {
        'appVersion': appVersion,
        'installed': Map<String, String>.of(installed),
        'installedSource': AppReportRedactor.reducePaths(
          AppReportRedactor.fromPlatform().redactText(_installedSource),
        ),
        'installedConfirmedOnly': _confirmed.keys.toList(),
        'lastSync': lastSync?.toIso8601String(),
        'downloadFilterActive': downloadFilter.isActive,
        'hiddenByFilter': hiddenByFilter,
        'inventory': [
          for (final plugin in plugins)
            {
              'id': plugin.id,
              'name': plugin.name,
              'manifestId': plugin.manifestId,
              'catalogVersion': plugin.version,
              'compatibleWith': plugin.compatibleWith,
              'maxAppVersion': plugin.maxAppVersion,
              'mirroredVersions': plugin.localFiles.keys.toList(),
              'targetVersion': targetOf(plugin)?.version,
              'status': statusOf(plugin).name,
              'directInstall': canDirectInstall(plugin),
              'development': isDevelopmentInOtzaria(plugin),
            },
        ],
      };

  /// פרטי השירות של תוסף כפי שירדו למראה, או `null`. מקומי בלבד.
  Future<PluginServiceInfo?> serviceInfoOf(StorePlugin plugin) async {
    final info = await _manager.loadServiceInfo(plugin.id);
    return info != null && info.current.pluginVersion == versionOf(plugin)
        ? info
        : null;
  }

  Future<ServiceDetection> detectService(PluginServiceInfo info) =>
      _manager.detectService(info);

  Future<ServiceInstallerFile?> serviceInstallerOnDrive(
          PluginServiceInfo info) =>
      _manager.serviceInstallerFor(info);

  Future<void> installService(
      PluginServiceInfo info, ServiceInstallerFile file) async {
    final t = AppL10n.strings.plugins;
    final blocked = mirrorReadBlockedReason ??
        (isReadingMirror || _closing ? t.actionsBlockedDelivering : null);
    if (blocked != null) throw PluginServiceInstallException(blocked);
    _deliveryRuns++;
    notifyListeners();
    try {
      await _manager.installService(info, file);
    } finally {
      _deliveryRuns--;
      _signalIdle();
      if (!isDisposed) notifyListeners();
    }
  }

  bool canDirectInstall(StorePlugin plugin) =>
      targetOf(plugin)?.supportsDirectInstall ?? plugin.supportsDirectInstall;

  ({Set<String> installable, bool hasOlder}) storedInstallOptions(
      StorePlugin plugin) {
    final installable = <String>{};
    var hasOlder = false;
    if (plugin.hasService ||
        isDevelopmentInOtzaria(plugin) ||
        plugin.localFiles.length < 2) {
      return (installable: installable, hasOlder: false);
    }
    final primary = targetOf(plugin)?.version;
    final installed = installedVersionOf(plugin);
    for (final entry in plugin.versions) {
      if (entry.version == primary ||
          plugin.localFileFor(entry.version) == null ||
          !entry.supportsDirectInstall ||
          !isCompatibleWithApp(entry, appVersion)) {
        continue;
      }
      final comparison = installed == null
          ? 1
          : comparePluginVersions(entry.version, installed);
      if (comparison > 0) installable.add(entry.version);
      if (comparison < 0) hasOlder = true;
    }
    return (installable: installable, hasOlder: hasOlder);
  }

  String suggestedFileName(StorePlugin plugin) =>
      _manager.suggestedFileName(plugin, appVersion: appVersion);

  /// נתיב מוחלט לנכס (תמונה / צילום מסך) שנשמר בקטלוג כנתיב יחסי.
  String? assetPath(String? relativePath) {
    final root = pluginsDir;
    if (root == null || relativePath == null || relativePath.isEmpty) {
      return null;
    }
    return PluginMirrorStore.resolveAgainst(root, relativePath);
  }

  Future<PluginInstallResult> saveCopy(
    StorePlugin plugin,
    String destPath,
  ) async {
    if (mirrorReadBlockedReason case final reason?) {
      return PluginInstallResult.failure(reason);
    }
    _savingCopies++;
    notifyListeners();
    try {
      return await _manager.saveCopy(plugin, destPath, appVersion: appVersion);
    } finally {
      _savingCopies--;
      if (!isDisposed) notifyListeners();
    }
  }

  int _savingCopies = 0;

  /// למה אי אפשר לקרוא מהמראה עכשיו, או `null`: סנכרון או הורדה כותבים בה.
  String? get mirrorReadBlockedReason {
    final t = AppL10n.strings.plugins;
    if (isSyncing) return t.actionsBlockedSyncing;
    if (_applyingFilter || (mirrorWrittenElsewhere?.call() ?? false)) {
      return t.actionsBlockedElsewhere;
    }
    return null;
  }

  /// מסירה, שמירת עותק או העתקת החנות קוראות עכשיו מהמראה.
  bool get isReadingMirror =>
      _delivering.isNotEmpty ||
      _deliveryRuns > 0 ||
      _savingCopies > 0 ||
      _exportRun != null;

  Future<PluginInstallResult> directInstall(StorePlugin plugin) =>
      _directInstall(plugin, null);

  /// [version] `null` = הבילד שהחנות מציעה; אחרת בילד מסוים שכבר בכונן.
  Future<PluginInstallResult> _directInstall(
    StorePlugin plugin,
    String? version,
  ) async {
    // Older portable runners forward links to the user folder (#196).
    if (Platform.isWindows &&
        appVersion != null &&
        compareAppVersions(appVersion, '0.9.98.2') < 0 &&
        OtzariaDataRoot.portableRoot(
              await _manager.otzariaLaunchPath?.call(),
              operatingSystem: 'windows',
            ) !=
            null &&
        (await isOtzariaRunning?.call() ?? false)) {
      final reason =
          AppL10n.strings.plugins.legacyPortableInstallRequiresClosedApp;
      AppLogger.instance.info(reason);
      return PluginInstallResult.failure(reason);
    }
    final handedOffAt = DateTime.now();
    var current = plugin;
    final result = version != null
        ? await _manager.installStoredVersion(
            plugin,
            version,
            appVersion: appVersion,
          )
        : await _manager.directInstall(
            plugin,
            appVersion: appVersion,
            onPluginUpdated: (updated) {
              current = updated;
              _replacePlugin(updated);
            },
          );
    if (result.success) {
      watchForInstall(
        current,
        deliveredPath: result.deliveredPath,
        handedOffAt: handedOffAt,
      );
    } else {
      AppLogger.instance.error(
        'התקנה ישירה של ${plugin.name} נכשלה: ${result.error}',
      );
    }
    return result;
  }

  final _delivering =
      <String, ({String? version, Future<PluginInstallResult> run})>{};

  /// התוסף נמסר לאוצריא ברגע זה — לכל תוסף בנפרד.
  bool isDelivering(StorePlugin plugin) => _delivering.containsKey(plugin.id);

  /// מסירה כלשהי רצה — קוראת קובץ מהמראה.
  bool get isDeliveringAny => _delivering.isNotEmpty;

  /// [directInstall] עם סימון "בשליחה" עד שהמסירה חוזרת; חריגה היא כישלון של
  /// התוסף הזה. בקשות זהות מצטרפות למסירה שכבר רצה.
  Future<PluginInstallResult> deliver(StorePlugin plugin, {String? version}) {
    if (_delivering[plugin.id] case final running?) {
      if (running.version == version) return running.run;
      return Future.value(PluginInstallResult.failure(
        AppL10n.strings.plugins.actionsBlockedDelivering,
      ));
    }
    if (_closing) return Future.value(const PluginInstallResult.failure(null));
    // מסירה עשויה גם להוריד קובץ חסר אל המראה — ולכן לא באמצע העתקה.
    final blocked = mirrorReadBlockedReason ??
        (isExporting ? AppL10n.strings.plugins.actionsBlockedExporting : null);
    if (blocked != null) {
      return Future.value(PluginInstallResult.failure(blocked));
    }
    if (version != null) {
      plugin = byId(plugin.id) ?? plugin;
      if (!storedInstallOptions(plugin).installable.contains(version)) {
        return Future.value(PluginInstallResult.failure(
          AppL10n.strings.pluginsDomain.noCompatibleBuild,
        ));
      }
    }
    final run = _deliver(plugin, version).whenComplete(() {
      _delivering.remove(plugin.id);
      _signalIdle();
      if (!isDisposed) notifyListeners();
    });
    _delivering[plugin.id] = (version: version, run: run);
    notifyListeners();
    return run;
  }

  Future<PluginInstallResult> _deliver(
    StorePlugin plugin,
    String? version,
  ) async {
    try {
      return version == null
          ? await directInstall(plugin)
          : await _directInstall(plugin, version);
    } catch (error, stackTrace) {
      AppLogger.instance.error(
        'מסירת ${plugin.name} לאוצריא נכשלה',
        error,
        stackTrace,
      );
      return const PluginInstallResult.failure(null);
    }
  }

  /// "עדכון הכול" שרץ: כמה נשלחו מתוך כמה. `null` כשאינו רץ.
  ({int done, int total})? updateAllRun;
  bool get isUpdatingAll => updateAllRun != null;
  bool _stopUpdateAll = false;
  bool get updateAllStopRequested => _stopUpdateAll;

  void stopUpdateAll() {
    if (!isUpdatingAll || _stopUpdateAll) return;
    _stopUpdateAll = true;
    notifyListeners();
  }

  /// "עדכון הכול" מהחנות. רץ בקונטרולר ולא במסך: הוא משימה ארוכה שממשיכה
  /// גם כשעוברים מסך, ונעצר רק ב-[stopUpdateAll]. `null` — כבר רץ.
  Future<PluginUpdateAllOutcome?> updateAll(List<StorePlugin> targets) async {
    if (isUpdatingAll || targets.isEmpty) return null;
    _stopUpdateAll = false;
    updateAllRun = (done: 0, total: targets.length);
    notifyListeners();
    final failed = <({StorePlugin plugin, String? error})>[];
    try {
      final sent = await deliverUpdates(
        plugins: targets,
        isCancelled: () => _stopUpdateAll,
        onDelivered: (plugin, result) {
          if (!result.success) {
            failed.add((plugin: plugin, error: result.error));
          }
          final run = updateAllRun;
          if (run != null) {
            updateAllRun = (done: run.done + 1, total: run.total);
          }
        },
      );
      final stopped =
          _stopUpdateAll && sent.length + failed.length < targets.length;
      return (sent: sent, failed: failed, stopped: stopped);
    } finally {
      // אחרת longTaskRunning נשאר תקוע עד סוף ההרצה.
      updateAllRun = null;
      _stopUpdateAll = false;
      if (!isDisposed) notifyListeners();
    }
  }

  /// מוסר לאוצריא, אחד אחרי השני, את העדכונים שאפשר להתקין ישירות
  /// ([plugins], וכברירת מחדל [deliverableUpdates]). מחזיר מה נשלח בהצלחה.
  Future<List<StorePlugin>> deliverUpdates({
    List<StorePlugin>? plugins,
    void Function(StorePlugin plugin)? onDelivering,
    void Function(StorePlugin plugin, PluginInstallResult result)? onDelivered,
    bool Function()? isCancelled,
  }) async {
    final sent = <StorePlugin>[];
    var first = true;
    // אוחז במראה לכל הרצף: גם ברווח שבין מסירה למסירה (ראו [isReadingMirror]).
    _deliveryRuns++;
    try {
      for (final plugin in plugins ?? deliverableUpdates) {
        if (isDisposed || _closing || (isCancelled?.call() ?? false)) break;
        if (!first) await Future<void>.delayed(pluginUpdateDeliverySpacing);
        first = false;
        if (isDisposed || _closing || (isCancelled?.call() ?? false)) break;
        onDelivering?.call(plugin);
        var canDeliver = true;
        if (plugin.hasService) {
          final info = await serviceInfoOf(plugin);
          canDeliver = info != null &&
              (await detectService(info)).status ==
                  ServiceDetectionStatus.compatible;
          if (isDisposed || _closing || (isCancelled?.call() ?? false)) break;
        }
        final result = canDeliver
            ? await deliver(plugin)
            : PluginInstallResult.failure(
                AppL10n.strings.plugins.serviceNeedsManualInstall);
        if (result.success) sent.add(plugin);
        onDelivered?.call(plugin, result);
      }
    } finally {
      _deliveryRuns--;
      _signalIdle();
      // הבית, היציאה והחנות קוראים אותו מהמאזינים.
      if (!isDisposed) notifyListeners();
    }
    return sent;
  }

  int _deliveryRuns = 0;

  /// רצף מסירות ("עדכון הכול", שלב התוספים של "עדכון כאן") עוד לא הסתיים.
  bool get isDeliveryRunActive => _deliveryRuns > 0;

  bool _closing = false;
  Completer<void>? _idle;

  /// סגירה אושרה: שום מסירה חדשה לא מתחילה, וממתינים לאלה שבשליחה (וברצף —
  /// לכל היותר עוד מרווח אחד). אין כאן מגבלת זמן; ראו [resumeDeliveries].
  Future<void> stopDeliveriesAndWait() {
    _closing = true;
    if (_delivering.isEmpty && _deliveryRuns == 0) return Future.value();
    return (_idle ??= Completer<void>()).future;
  }

  /// "חזרה לכלי" מהמתנת הסגירה: מסירות מותרות שוב. רצף שכבר יצא מהלולאה
  /// (נעצר ברווח) אינו חוזר; רצף שעוד במסירה ממשיך כרגיל.
  void resumeDeliveries() => _closing = false;

  void _signalIdle() {
    if (_delivering.isNotEmpty || _deliveryRuns > 0) return;
    _idle?.complete();
    _idle = null;
  }

  /// עדכונים שאוצריא יכולה לקבל ישירות.
  List<StorePlugin> get deliverableUpdates =>
      updatablePlugins.where(canDirectInstall).toList(growable: false);

  void _replacePlugin(StorePlugin updated) {
    plugins = [
      for (final entry in plugins) entry.id == updated.id ? updated : entry,
    ];
    _invalidateDerived();
    notifyListeners();
  }

  Future<PluginInstallResult> openHomepage(String url) =>
      _manager.openExternalUrl(url);

  // ── סינון ─────────────────────────────────────────────────────────────────

  void setSection(PluginStoreSection value) {
    if (section == value) return;
    section = value;
    _invalidateDerived();
    if (categoryFilter case final slug?
        when !shownCategories.any((c) => c.slug == slug)) {
      categoryFilter = null;
    }
    if (tagFilter case final tag?
        when !plugins.any((p) => inActiveSection(p) && p.tags.contains(tag))) {
      tagFilter = null;
    }
    _invalidateDerived();
    notifyListeners();
  }

  void setSearch(String value) {
    if (search == value) return;
    search = value;
    _invalidateDerived();
    notifyListeners();
  }

  void setStatusFilter(PluginStatusFilter value) {
    if (statusFilter == value) return;
    statusFilter = value;
    _invalidateDerived();
    notifyListeners();
  }

  void setCategory(String? slug) {
    if (categoryFilter == slug) return;
    categoryFilter = slug;
    _invalidateDerived();
    notifyListeners();
  }

  void setTagFilter(String? value) {
    if (tagFilter == value) return;
    tagFilter = value;
    _invalidateDerived();
    notifyListeners();
  }

  void setSortMode(PluginSortMode value) {
    if (sortMode == value) return;
    sortMode = value;
    _invalidateDerived();
    notifyListeners();
  }

  void setInstallFilter(PluginInstallFilter value) {
    if (installFilter == value) return;
    installFilter = value;
    _invalidateDerived();
    notifyListeners();
  }

  /// כמה מסננים פעילים מתחת ל"עוד סינון" (יציבות ותגית).
  int get moreFiltersCount =>
      (statusFilter == PluginStatusFilter.all ? 0 : 1) +
      (tagFilter == null ? 0 : 1);

  /// "ניקוי החיפוש והסינון" — כל מה שמצמצם את הרשימה, בבת אחת.
  void clearFilters() => _resetFilters(PluginInstallFilter.all);

  /// ההודעה שבבית: רק החדשים, בלי חיפוש או סינון שנשארו מביקור קודם —
  /// בלשונית שיש בה חדש, אחרת ההודעה מובילה לרשימה ריקה.
  void showNewPlugins() {
    final fresh = _newForStoreIds;
    final verifiedFresh = plugins.any(
      (p) => fresh.contains(p.id) && p.section == PluginStoreSection.verified,
    );
    section = hasSections && fresh.isNotEmpty && !verifiedFresh
        ? PluginStoreSection.independent
        : PluginStoreSection.verified;
    _resetFilters(PluginInstallFilter.newOnes);
  }

  void _resetFilters(PluginInstallFilter install) {
    search = '';
    categoryFilter = null;
    statusFilter = PluginStatusFilter.all;
    tagFilter = null;
    installFilter = install;
    _invalidateDerived();
    notifyListeners();
  }

  // ── בחירה וקבוצות ─────────────────────────────────────────────────────────

  final Set<String> _selected = {};

  /// קבוצות שנשמרו, בסדר השמירה.
  List<PluginGroup> groups = const [];

  bool isSelected(StorePlugin plugin) => _selected.contains(plugin.id);

  /// המסומנים שעדיין בחנות, בסדר הקטלוג.
  List<StorePlugin> get selectedPlugins =>
      _selectedPlugins ??= List<StorePlugin>.unmodifiable(
        plugins.where((plugin) => _selected.contains(plugin.id)),
      );
  List<StorePlugin>? _selectedPlugins;

  int get selectedCount => selectedPlugins.length;

  void toggleSelected(StorePlugin plugin) {
    if (!_selected.remove(plugin.id)) _selected.add(plugin.id);
    _selectionChanged();
  }

  /// מוסיף לסימון, בלי לגעת במה שכבר מסומן.
  void selectPlugins(Iterable<StorePlugin> toAdd) {
    _selected.addAll(toAdd.map((plugin) => plugin.id));
    _selectionChanged();
  }

  void clearSelection() {
    if (_selected.isEmpty) return;
    _selected.clear();
    _selectionChanged();
  }

  /// מחליף את הסימון בקבוצה. מזהה שכבר אינו בחנות נשמט בשקט.
  void applyGroup(PluginGroup group) {
    _selected
      ..clear()
      ..addAll(group.ids.where(_pluginsById.containsKey));
    _selectionChanged();
  }

  /// הסימון הנוכחי הוא בדיוק הקבוצה הזו (מה שעוד בחנות).
  bool isGroupSelected(PluginGroup group) {
    final wanted = group.ids.where(_pluginsById.containsKey).toSet();
    return wanted.isNotEmpty &&
        wanted.length == selectedCount &&
        wanted.every(_selected.contains);
  }

  void _selectionChanged() {
    _selectedPlugins = null;
    // "מסומנים" שהתרוקן אינו מסנן — הרשימה לא נשארת ריקה בלי הסבר.
    final wasSelected = installFilter == PluginInstallFilter.selected;
    if (wasSelected && selectedCount == 0) {
      installFilter = PluginInstallFilter.all;
    }
    if (wasSelected) _invalidateDerived();
    notifyListeners();
  }

  /// שומר את הסימון כקבוצה. שם שכבר קיים (בלי הבדל רווחים ואותיות) מוחלף
  /// במקומו. `false` — קריאה בלבד, שם ריק או שאין סימון. כשל כתיבה נזרק
  /// בלי לשנות את הקבוצות הקיימות.
  Future<bool> saveSelectionAsGroup(String name) async {
    final trimmed = name.trim();
    final ids = [for (final plugin in selectedPlugins) plugin.id];
    if (groupsReadOnly || trimmed.isEmpty || ids.isEmpty) return false;
    return _groupEdits.run(() async {
      final key = trimmed.toLowerCase();
      final group = PluginGroup(name: trimmed, ids: ids);
      final index = groups.indexWhere((g) => g.name.toLowerCase() == key);
      final next = index < 0
          ? [...groups, group]
          : [
              for (var i = 0; i < groups.length; i++)
                i == index ? group : groups[i],
            ];
      await _groupsStore?.save(next);
      groups = next;
      if (!isDisposed) notifyListeners();
      return true;
    });
  }

  bool hasGroupNamed(String name) {
    final key = name.trim().toLowerCase();
    return groups.any((group) => group.name.toLowerCase() == key);
  }

  Future<void> deleteGroup(PluginGroup group) => _groupEdits.run(() async {
        if (groupsReadOnly) return;
        // שמירה קודמת בתור עשויה להחליף את האובייקט — השם הוא זהות הקבוצה.
        final key = group.name.trim().toLowerCase();
        final next = [
          for (final entry in groups)
            if (entry.name.trim().toLowerCase() != key) entry,
        ];
        await _groupsStore?.save(next);
        groups = next;
        if (!isDisposed) notifyListeners();
      });

  bool _groupsLoaded = false;

  Future<void> _loadGroups() async {
    final store = _groupsStore;
    if (store == null || _groupsLoaded) return;
    _groupsLoaded = true;
    final loaded = await store.load();
    if (groups.isEmpty) groups = loaded;
  }

  // ── תוצרים מחושבים, ממוזנים ───────────────────────────────────────────────
  // כל אלה נקראו ישירות מ-`build`, ולכן חושבו מחדש בכל בנייה של המסך — כולל
  // בכל דיווח התקדמות של הורדה. `filtered` לבדו הוא `statusOf` לכל תוסף
  // ו-`allTags` הוא מיון. הם משתנים רק כשהקטלוג או הסינון משתנים, ולכן
  // נשמרים עד ל-[_invalidateDerived].
  List<StorePlugin>? _filtered;
  List<String>? _allTags;
  List<StorePlugin>? _updatable;
  List<StorePlugin>? _newPlugins;
  Map<String, StorePlugin>? _byId;
  List<PluginStoreCategory>? _shownCategories;
  bool? _hasSections;

  void _invalidateDerived() {
    _hasSections = null;
    _selectedPlugins = null;
    _filtered = null;
    _allTags = null;
    _updatable = null;
    _newPlugins = null;
    _byId = null;
    _shownCategories = null;
  }

  bool _passesInstallFilter(StorePlugin plugin, Set<String> newIds) =>
      switch (installFilter) {
        PluginInstallFilter.all => true,
        PluginInstallFilter.newOnes => newIds.contains(plugin.id),
        PluginInstallFilter.installed => installedVersionOf(plugin) != null,
        PluginInstallFilter.notInstalled => installedVersionOf(plugin) == null,
        PluginInstallFilter.selected => _selected.contains(plugin.id),
      };

  final Map<StorePlugin, List<String>> _searchTexts = Map.identity();

  bool _matchesQuery(StorePlugin plugin, String query) => _searchTexts
      .putIfAbsent(
          plugin,
          () => [
                for (final text in [
                  plugin.name,
                  plugin.shortDescription,
                  plugin.description,
                  plugin.author,
                  ...plugin.tags,
                ])
                  normalizeStoreText(text),
              ])
      .any((text) => text.contains(query));

  /// הרשימה המוצגת: חיפוש, קטגוריה, מותקנים, יציבות ותגית — יחד.
  List<StorePlugin> get filtered => _filtered ??= _filterIn(section);

  /// כמה תוספים הסינון הנוכחי היה מציג בלשונית השנייה — כשבזו אין כלום.
  int get matchesInOtherSection => !hasSections
      ? 0
      : _filterIn(section == PluginStoreSection.verified
              ? PluginStoreSection.independent
              : PluginStoreSection.verified)
          .length;

  List<StorePlugin> _filterIn(PluginStoreSection shown) => _sorted(
        _matching(
          shown,
          categoryFilter == null ? null : categoryBySlug(categoryFilter!),
        ).toList(growable: false),
      );

  /// מה שהסינון הנוכחי מציג בלשונית [shown] כשהקטגוריה היא [category]
  /// (`null` = "הכול"): חיפוש, מותקנים, יציבות ותגית.
  Iterable<StorePlugin> _matching(
    PluginStoreSection shown,
    PluginStoreCategory? category,
  ) {
    final query = normalizeStoreQuery(search);
    final members = category?.pluginIds.toSet();
    final newIds = installFilter == PluginInstallFilter.newOnes
        ? _newForStoreIds
        : const <String>{};
    return plugins.where((plugin) {
      if (hasSections && plugin.section != shown) return false;
      if (members != null && !members.contains(plugin.id)) return false;
      if (!_passesInstallFilter(plugin, newIds)) return false;
      if (statusFilter == PluginStatusFilter.stable &&
          plugin.status != 'stable') {
        return false;
      }
      if (statusFilter == PluginStatusFilter.experimental &&
          !isExperimentalPluginStatus(plugin.status)) {
        return false;
      }
      if (tagFilter != null && !plugin.tags.contains(tagFilter)) {
        return false;
      }
      return query.isEmpty || _matchesQuery(plugin, query);
    });
  }

  /// מיון יורד לפי תאריך; תוסף בלי תאריך (קטלוג ישן) בסוף. שוויון שומר על
  /// סדר הקטלוג — `sort` של Dart אינו יציב, ולכן האינדקס משמש שובר שוויון.
  List<StorePlugin> _sorted(List<StorePlugin> list) {
    final String Function(StorePlugin)? key = switch (sortMode) {
      PluginSortMode.recommended => null,
      PluginSortMode.newest => (p) => p.publishedAt,
      PluginSortMode.updated => (p) => p.displayUpdatedDate,
    };
    if (key == null) return list;
    final indexed = [for (var i = 0; i < list.length; i++) (i, list[i])]
      ..sort((a, b) {
        final byDate = key(b.$2).compareTo(key(a.$2));
        return byDate != 0 ? byDate : a.$1.compareTo(b.$1);
      });
    return [for (final entry in indexed) entry.$2];
  }

  Map<String, StorePlugin> get _pluginsById =>
      _byId ??= {for (final plugin in plugins.reversed) plugin.id: plugin};

  /// הקטגוריות שיש בהן תוסף אחד לפחות בלשונית — שבב ריק אינו מוביל לשום מקום.
  List<PluginStoreCategory> get shownCategories => _shownCategories ??= [
        for (final category in categories)
          if (pluginsIn(category).any(inActiveSection)) category,
      ];

  /// המונה שעל שבב קטגוריה (`null` = "הכול"): כמה תוספים הלחיצה עליו תציג
  /// עם החיפוש ושאר המסננים. בלעדיהם השבב הבטיח תוצאות שהלחיצה לא מציגה
  /// (#479).
  int countIn(PluginStoreCategory? category) =>
      _matching(section, category).length;

  PluginStoreCategory? categoryBySlug(String slug) {
    for (final category in categories) {
      if (category.slug == slug) return category;
    }
    return null;
  }

  /// תוספי הקטגוריה בסדר הידני שנקבע באתר. מזהה שאין לו תוסף בקטלוג מדולג.
  List<StorePlugin> pluginsIn(PluginStoreCategory category) => [
        for (final id in category.pluginIds)
          if (_pluginsById[id] case final plugin?) plugin,
      ];

  /// שם התצוגה של קטגוריה לפי ה-slug שנשמר על התוסף.
  String categoryName(String slug) => categoryBySlug(slug)?.name ?? slug;

  List<String> get allTags => _allTags ??= () {
        final tags = <String>{};
        for (final plugin in plugins) {
          tags.addAll(plugin.tags);
        }
        return tags.toList()..sort();
      }();

  // ── תוספים חדשים ──────────────────────────────────────────────────────────

  /// מה שהטוסט של החנות והחלון שבמסך הראשי כבר הכירו במחשב הזה. `null` =
  /// אין נקודת התחלה (אין תיקיית כתיבה, או שהקטלוג עוד ריק) — ואז אין הודעות.
  Set<String>? _seenIds;
  Set<String>? _notifiedIds;

  /// הרגע שבו קטלוג לא ריק נטען לראשונה במחשב הזה רק **קובע נקודת התחלה**:
  /// בלי זה מחשב חדש היה מכריז על כל החנות כחדשה. קטלוג ריק אינו נקודת
  /// התחלה — אחרת הסנכרון הראשון היה מכריז על כולו.
  Future<void> _loadKnown() async {
    final known = _known;
    if (known == null) return;
    var seen = await known.loadSeen();
    var notified = await known.loadNotified();
    if (seen == null && plugins.isNotEmpty) {
      final ids = plugins.map((plugin) => plugin.id).toList();
      await known.recordSeen(ids);
      await known.recordNotified(ids);
      seen = ids.toSet();
      notified = ids.toSet();
    }
    _seenIds = seen;
    _notifiedIds = notified ?? seen;
  }

  /// תוסף חדש לפי המדד של החנות הרשמית: לא מותקן כאן, ויש לו בילד שרץ.
  bool _isNewCandidate(StorePlugin plugin) {
    final status = statusOf(plugin);
    return status == PluginInstallStatus.notInstalled ||
        status == PluginInstallStatus.unknown;
  }

  /// תוספים שעוד לא הוצגו בטוסט של החנות במחשב הזה.
  List<StorePlugin> get newPlugins {
    final seen = _seenIds;
    if (seen == null) return const [];
    return _newPlugins ??= plugins
        .where((p) => !seen.contains(p.id) && _isNewCandidate(p))
        .toList(growable: false);
  }

  /// תוספים שהחלון שבמסך הראשי עוד לא הזכיר. מי שכבר נראה בחנות אינו חדש.
  List<StorePlugin> get newPluginsForHome {
    final seen = _seenIds;
    final notified = _notifiedIds;
    if (seen == null || notified == null) return const [];
    return plugins
        .where(
          (p) =>
              !seen.contains(p.id) &&
              !notified.contains(p.id) &&
              _isNewCandidate(p),
        )
        .toList(growable: false);
  }

  /// "חדשים" בחנות: מה שסומן בהרצה הזו ומה שעוד לא נרשם, כך שתוסף שהגיע
  /// בסנכרון מופיע מיד, לפני שהמסך רשם אותו.
  Set<String> get _newForStoreIds => {
        ..._newThisRun,
        for (final plugin in newPlugins) plugin.id,
      }..retainAll({for (final plugin in plugins) plugin.id});

  int get newForStoreCount {
    final ids = _newForStoreIds;
    return plugins
        .where((p) => inActiveSection(p) && ids.contains(p.id))
        .length;
  }

  /// מה שסומן "חדש" בהרצה הזו — השבב נשאר עד סוף ההרצה, גם אחרי הרישום.
  final Set<String> _newThisRun = {};
  bool isNewThisRun(StorePlugin plugin) => _newThisRun.contains(plugin.id);

  /// רושם שהחנות הציגה את התוספים האלה כחדשים.
  Future<void> markNewSeen(Iterable<StorePlugin> shown) async {
    final ids = shown.map((plugin) => plugin.id).toList();
    if (ids.isEmpty) return;
    _newThisRun.addAll(ids);
    _seenIds = {...?_seenIds, ...ids};
    _newPlugins = null;
    _filtered = null;
    await _known?.recordSeen(ids);
  }

  /// רושם שהחלון שבמסך הראשי הזכיר את התוספים האלה.
  Future<void> markHomeNotified(Iterable<StorePlugin> shown) async {
    final ids = shown.map((plugin) => plugin.id).toList();
    if (ids.isEmpty) return;
    _notifiedIds = {...?_notifiedIds, ...ids};
    await _known?.recordNotified(ids);
  }

  /// תוספים שמותקנים אצל המשתמש בגרסה ישנה מזו שבחנות.
  List<StorePlugin> get updatablePlugins => _updatable ??= plugins
      .where((p) => statusOf(p) == PluginInstallStatus.updateAvailable)
      .toList(growable: false);

  int get installedCount => installed.length;

  @override
  void dispose() {
    _installWatch?.cancel();
    _installResults.clear();
    unawaited(_installDone.close());
    unawaited(_installRejected.close());
    _manager.dispose();
    super.dispose();
  }
}

/// פעולה על מראה התוספים נדחתה כי פעולה מתנגשת רצה. [message] מוכן להצגה.
class PluginMirrorBusy implements Exception {
  const PluginMirrorBusy(this.message);

  final String message;

  @override
  String toString() => message;
}

/// תוסף שנמסר לאוצריא וממתין לאישור מהדיסק. [versionBefore] הוא מה שהיה
/// מותקן ברגע המסירה — כל שינוי ממנו הוא ההוכחה שההתקנה הסתיימה.
class _PendingInstall {
  const _PendingInstall({
    required this.name,
    required this.manifestId,
    required this.versionBefore,
    required this.deadline,
    required this.hardDeadline,
    required this.handedOffAt,
    this.deliveredPath,
  });

  final String name;
  final String manifestId;
  final String? versionBefore;
  final DateTime deadline;
  final DateTime hardDeadline;
  final DateTime handedOffAt;
  final String? deliveredPath;
}
