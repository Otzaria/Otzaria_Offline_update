import 'dart:async';
import 'dart:io';

import 'package:custom_apps_manager/custom_apps_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;

import '../services/announced_apps_store.dart';
import '../services/app_logger.dart';
import '../services/coalescing_loader.dart';
import '../services/custom_app_detection_snapshot.dart';
import '../services/exe_icon_extractor.dart';
import '../services/failure_text.dart';
import '../services/serial_queue.dart';
import 'dispose_guard.dart';
import 'progress_notifier.dart';

typedef CustomAppDownloadResult = ({
  StoredInstaller? installer,
  bool cancelled,
});

typedef CustomAppsBatchDownloadResult = ({
  int checked,
  int downloaded,
  int failed,
  int notChecked,
  bool cancelled,
});

class _CustomAppDownload {
  _CustomAppDownload({required this.all});

  final bool all;
  bool cancelRequested = false;
}

/// הגרסה המוטבעת בקובץ הרצה, או `null`. ציבורי כי הבונה משתמש בו כדי
/// להציע גרסה מתוך קובץ ההתקנה עצמו — ב-Inno ובדומיו זו בדרך כלל הגרסה
/// של התוכנה, וזה חוסך מהמשתמש להקליד אותה.
String? readInstallerVersion(String path) =>
    CustomAppsController._readInstalledVersion(path);

bool customAppOnlineIsNewer(String online, String? stored) {
  if (stored == null) return true;
  if (online == stored) return false;
  final left = OtzariaUpdateCheckResult.normalizeVersion(online);
  final right = OtzariaUpdateCheckResult.normalizeVersion(stored);
  if (!_hasNumericBase(left) || !_hasNumericBase(right)) return true;
  final order = OtzariaUpdateCheckResult.compareVersions(left, right);
  if (order != 0) return order > 0;
  return left.contains('-') && right.contains('-') && left != right;
}

bool _hasNumericBase(String version) {
  final dash = version.indexOf('-');
  final base = dash < 0 ? version : version.substring(0, dash);
  return base
      .split('.')
      .every((part) => part.isNotEmpty && int.tryParse(part) != null);
}

/// תוכנה מותאמת אחת, כפי שהמסך צריך אותה: התיאור, מה שמור על הכונן, ומה
/// מותקן על המחשב הזה.
class CustomAppView {
  const CustomAppView({required this.entry, this.installed});

  final CustomAppEntry entry;

  /// מה שנמצא על **המחשב הזה**. `null` = לא נמצאה התקנה, וזה מצב תקין.
  final CustomAppInstallState? installed;

  AppDescriptor get descriptor => entry.descriptor;
  StoredInstaller? get storedInstaller => entry.installer;

  bool get canInstall => entry.hasInstaller;
  bool get canLaunch => installed != null;

  /// התקנה שנמצאה היא עדות גם כשהרשומה עדיין חסרה כללי זיהוי.
  bool get canDetect =>
      installed != null || (descriptor.detect.exeName ?? '').isNotEmpty;

  String? get knownInstalledVersion {
    final version = installed?.version;
    return version != null &&
            _hasNumericBase(OtzariaUpdateCheckResult.normalizeVersion(version))
        ? version
        : null;
  }

  /// מה שהכונן מציע למחשב הזה — עליו נפתחת הודעת הכניסה למסך.
  ///
  /// **הכול נקרא מהדיסק ולא מהרשת.** שתי שתיקות מכוונות: בלי כללי זיהוי
  /// אנחנו לא יודעים אם התוכנה מותקנת, ובהתקנה שגרסתה אינה נקראית אין מה
  /// להשוות — "לא ידוע" אינו "יש עדכון", ולנדנד עליו בכל כניסה זה רעש.
  CustomAppPending get pending {
    final stored = storedInstaller;
    if (stored == null || !canDetect) return CustomAppPending.none;

    final current = installed;
    if (current == null) return CustomAppPending.notInstalled;

    final version = knownInstalledVersion;
    if (version == null) return CustomAppPending.none;
    return OtzariaUpdateCheckResult.compareVersions(version, stored.version) < 0
        ? CustomAppPending.newerOnDrive
        : CustomAppPending.none;
  }
}

/// מה ממתין לתוכנה על הכונן. שני המצבים אינם זהים למשתמש: האחד הוא תוכנה
/// שעוד לא הגיעה למחשב הזה, והשני עדכון לתוכנה שכבר יושבת בו.
enum CustomAppPending { none, notInstalled, newerOnDrive }

/// איזו רשימה מוצגת במסך.
enum CustomAppsPage {
  /// כל התוכנות, בלי סינון. זה המצב ההתחלתי, וגם היחיד למי שלא הגדיר
  /// קטגוריות בכלל.
  all,

  /// קטגוריה אחת — ראו [CustomAppsController.openCategorySlug].
  category,

  /// מה שלא שויך לשום קטגוריה. מוצג רק כשיש בכלל קטגוריות.
  uncategorized,
}

class CustomAppsController extends ChangeNotifier
    with DisposeGuard, ProgressNotifier {
  CustomAppsController({
    required String mirrorRootDir,
    String? stateDir,
    String? trustFilePath,
    CustomAppsManager? manager,
    ExeIconExtraction? extractIcon,
    CustomAppDetectionSnapshot Function()? detectionSnapshot,
  }) {
    _mirrorRootDir = mirrorRootDir;
    _extractIcon = extractIcon ?? ExeIconExtractor.extract;
    _announced = stateDir == null ? null : AnnouncedAppsStore(stateDir);
    _newDetectionSnapshot =
        detectionSnapshot ?? CustomAppDetectionSnapshot.live;
    _manager = manager ??
        CustomAppsManager(
          resolveMirrorDir: () async => mirrorRootDir,
          readVersion: _readInstalledVersion,
          lookupUninstallDirs: _lookupUninstallDirs,
          lookupRunningProcess: _findRunningProcess,
          lookupUninstallEntries: _uninstallEntries,
          lookupInstalledExe: findInstalledExe,
          onLearningStarted: _markLearning,
          onLearnedRulesNotSaved: logLearnedRulesNotSaved,
          trustFilePath: trustFilePath,
        );
  }

  @visibleForTesting
  static void logLearnedRulesNotSaved(String id, FileSystemException error) =>
      AppLogger.maybeInstance?.warn(
        'שמירת כללי הזיהוי שנלמדו עבור $id נכשלה: $error',
      );

  void _markLearning() {
    isLearning = true;
    notifyListeners();
  }

  late final CustomAppsManager _manager;

  late final CustomAppDetectionSnapshot Function() _newDetectionSnapshot;

  static const Symbol _detectionSnapshotKey = #customAppDetectionSnapshot;

  /// שורש המראה. נשמר גם כאן ולא רק בתוך ה-manager, כי נתיבי המדיה
  /// נדרשים **סינכרונית** בזמן `build` — התיקייה עצמה קבועה כל ההרצה.
  late final String _mirrorRootDir;

  /// לאן נרשם "כבר הוצגה הודעה על התוכנה הזו במחשב הזה". `null` כשאין
  /// תיקיית כתיבה — אז הזיכרון הוא של ההרצה הנוכחית בלבד.
  late final AnnouncedAppsStore? _announced;

  /// המזהים שההודעה עליהם כבר נאמרה כאן. נטענים יחד עם הרשימה, ולכן הם
  /// מוכנים עוד לפני שהמסך מספיק לפתוח את ההודעה.
  Set<String> _announcedIds = {};

  List<CustomAppView> apps = const [];

  /// הקטגוריות שהמשתמש הגדיר, בסדר שנקבע. ריק הוא המצב הרגיל — קטגוריות
  /// הן תוספת, והמסך מסתדר בלעדיהן לגמרי.
  List<CustomAppCategory> categories = const [];

  int _busyCount = 0;
  bool get isBusy => _busyCount > 0;
  final SerialQueue _mediaQueue = SerialQueue();
  String? errorMessage;

  /// דולק כל זמן שממתינים לרישום ההסרה אחרי התקנה — עד דקה, כי קוד יציאה 0
  /// של מתקין אינו אומר שהרישום שלו כבר נכתב. המתנה בלי הודעה נראית כתקיעה.
  bool isLearning = false;

  /// הדגל היחיד שהממשק צריך כדי להחליט אם להציג משהו בכלל.
  bool get hasApps => apps.isNotEmpty;

  /// התוכנות שיש להן מה להציע למחשב הזה — ראו [CustomAppView.pending].
  List<CustomAppView> get pendingApps => [
        for (final app in apps)
          if (app.pending != CustomAppPending.none) app,
      ];

  /// מתוכן — אלה שההודעה עליהן **עוד לא נאמרה במחשב הזה**, והן היחידות
  /// שפותחות אותה. תוכנה שכבר הוכרזה כאן שותקת מכאן ואילך: הכרטיס שבמסך
  /// ממילא אומר את אותו הדבר בכל כניסה, וחלון קופץ שחוזר הוא נדנוד.
  List<CustomAppView> get unannouncedApps => [
        for (final app in pendingApps)
          if (!_announcedIds.contains(app.descriptor.id)) app,
      ];

  List<CustomAppView> get updateApps => [
        for (final app in apps)
          if (app.pending == CustomAppPending.newerOnDrive) app,
      ];

  bool get hasHomeOffer => updateApps.isNotEmpty;

  /// רושם שההודעה על [shown] נאמרה במחשב הזה, כדי שלא תיאמר בו שוב.
  Future<void> markAnnounced(Iterable<CustomAppView> shown) async {
    final ids = [for (final app in shown) app.descriptor.id];
    if (ids.isEmpty) return;
    _announcedIds = {..._announcedIds, ...ids};
    notifyListeners();
    await _announced?.record(ids);
  }

  /// נפתר בעצלתיים ובתוך `try`: פלטפורמה שאין לה קורא זורקת, וזה לא אמור
  /// למנוע מהרשימה להיטען — היא פשוט לא תדע גרסאות.
  static InstalledVersionReader? _versionReader;
  static bool _versionReaderResolved = false;

  static String? _readInstalledVersion(String exePath) {
    if (!_versionReaderResolved) {
      _versionReaderResolved = true;
      try {
        _versionReader = currentInstalledVersionReader();
      } catch (_) {
        _versionReader = null;
      }
    }
    try {
      return _versionReader?.readVersion(exePath);
    } catch (_) {
      // קובץ בלי שדה גרסה — "לא ידוע", לא כשל.
      return null;
    }
  }

  CustomAppDetectionSnapshot get _detectionSnapshot =>
      Zone.current[_detectionSnapshotKey] as CustomAppDetectionSnapshot? ??
      _newDetectionSnapshot();

  Future<String?> _findRunningProcess(String exeName) =>
      _detectionSnapshot.runningProcess(exeName);

  Future<List<String>> _lookupUninstallDirs(RegExp displayName) =>
      _detectionSnapshot.uninstallDirs(displayName);

  /// **כל** רישומי ההסרה, בלי סינון — זה מה שהופך צילום לפני/אחרי לאפשרי.
  ///
  /// הסריקה סינכרונית ועולה ~200ms, ולכן ההשוואה החוזרת ב-`InstallLearner`
  /// מאטה בהדרגה: לולאה צמודה הייתה נועצת את הממשק שוב ושוב לאורך דקה.
  static Future<List<UninstallEntry>> _uninstallEntries() async {
    try {
      return [
        for (final entry in await const WindowsInstallRegistry()
            .entriesOffUiIsolate(matchesDisplayName: _any))
          UninstallEntry(
            keyName: entry.keyName,
            displayName: entry.displayName,
            installDir: entry.installDir,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  static bool _any(String _) => true;

  static Future<String?> findInstalledExe(
    String dir,
    List<String> nameHints, {
    OtzariaTargetPlatform? platform,
  }) =>
      OtzariaAppLocator(platform: platform).findIn(
        dir,
        accept: (candidate) {
          if (p.extension(candidate).toLowerCase() != '.exe') return true;
          final name = InstallLearner.normalize(
            p.basenameWithoutExtension(candidate),
          );
          if (!name.endsWith('setup')) return true;
          final product = name.substring(0, name.length - 'setup'.length);
          return product.isNotEmpty &&
              nameHints.contains(name) &&
              !nameHints.any(
                  (hint) => hint.startsWith(product) && !hint.startsWith(name));
        },
        nameMatches: (candidate) => _nameMatchesHint(candidate, nameHints),
      );

  static bool _nameMatchesHint(String candidatePath, List<String> hints) {
    final name = InstallLearner.normalize(
      p.basenameWithoutExtension(candidatePath),
    );
    for (final hint in hints) {
      if (name.contains(hint)) return true;
    }
    return false;
  }

  final Set<String> _pendingRedetectIds = {};
  int _loadGen = 0;
  late final CoalescingLoader _loader = CoalescingLoader(_load);

  Future<void> load({String? redetect}) {
    if (redetect != null) _pendingRedetectIds.add(redetect);
    _loadGen++;
    return _loader.run();
  }

  Future<void> _load() async {
    final gen = _loadGen;
    final redetectIds = Set<String>.of(_pendingRedetectIds);
    _pendingRedetectIds.clear();
    try {
      final announcedIds = _announced == null ? null : await _announced.load();
      final loadedCategories = await _manager.loadCategories();
      final entries = await _manager.loadAll();
      final folderIds = await _manager.takenIds();
      final previous = {for (final app in apps) app.descriptor.id: app};
      final views = await runZoned(
        () async => [
          for (final entry in entries)
            CustomAppView(
              entry: entry,
              installed: switch (previous[entry.descriptor.id]) {
                final before?
                    when !redetectIds.contains(entry.descriptor.id) &&
                        _sameDetection(before.descriptor, entry.descriptor) =>
                  before.installed,
                _ => await _detectQuietly(entry.descriptor),
              },
            ),
        ],
        zoneValues: {_detectionSnapshotKey: _newDetectionSnapshot()},
      );
      final shownScreenshots = <String, List<String>>{};
      for (final entry in entries) {
        shownScreenshots[entry.descriptor.id] = await _existingScreenshotsOf(
          entry.descriptor,
        );
      }
      if (gen != _loadGen) return;
      if (announcedIds != null) {
        // A pending load must not forget a newer announcement.
        _announcedIds = {..._announcedIds, ...announcedIds};
      }
      categories = loadedCategories;
      _folderIds = folderIds;
      apps = views;
      _shownScreenshots = shownScreenshots;
      errorMessage = null;
    } catch (e) {
      AppLogger.maybeInstance?.warn('טעינת התוכנות המותאמות נכשלה: $e');
      if (gen != _loadGen) return;
      apps = const [];
      _shownScreenshots = const {};
    }
    notifyListeners();
  }

  static bool _sameDetection(AppDescriptor a, AppDescriptor b) =>
      a.installDir == b.installDir &&
      a.detect.exeName == b.detect.exeName &&
      a.detect.registryDisplayName == b.detect.registryDisplayName &&
      listEquals(a.detect.dirs, b.detect.dirs) &&
      ((a.detect.exeName ?? '').isNotEmpty &&
              (a.detect.registryDisplayName ?? '').isNotEmpty ||
          a.name == b.name && a.github?.repo == b.github?.repo);

  Future<CustomAppInstallState?> _detectQuietly(AppDescriptor d) async {
    try {
      return await _manager.detectInstalled(d);
    } catch (_) {
      return null;
    }
  }

  /// גרסה שנמצאה ברשת לכל תוכנה, לפי מזהה. ריק עד שנעשית בדיקה — בדיקה
  /// היא תמיד יזומה, כי היא הפעולה היחידה כאן שנוגעת ברשת.
  final Map<String, String> onlineVersions = {};

  /// תוכנות שהבדיקה שלהן ברשת נכשלה (בדרך כלל: אין חיבור). זה **אינו**
  /// מצב שגיאה שיש להתריע עליו — במחשב המנותק הוא הנורמה.
  final Set<String> onlineUnavailable = {};

  /// החריג של הבדיקה שנכשלה — למשל גיטהאב שהגביל את מספר הבקשות (#414).
  /// מחשב מחובר שגיטהאב חסם זמנית אינו "בלי רשת". נשמר החריג ולא הטקסט,
  /// כדי שהסיבה תוצג בשפה שנבחרה גם אחרי החלפת שפה.
  final Map<String, Object> _onlineFailures = {};

  /// מה לומר על תוכנה שב-[onlineUnavailable]: הסיבה המוכרת, או `null`
  /// כשזה כשל רשת רגיל או סיבה לא מוכרת.
  String? onlineFailureText(String id) {
    final error = _onlineFailures[id];
    if (error == null || !onlineUnavailable.contains(id)) return null;
    final known = knownFailureText(error);
    return known == AppL10n.strings.common.failureNetwork ? null : known;
  }

  /// הסיבה המוכרת הראשונה מבין התוכנות שהבדיקה שלהן נכשלה, לסיכום של
  /// פעולה מרוכזת — במקום "כנראה אין חיבור לרשת".
  String? get onlineFailureSummary {
    for (final app in _onlineApps) {
      if (onlineFailureText(app.descriptor.id) case final text?) return text;
    }
    return null;
  }

  /// התוכנות שנבדקות ברשת ברגע זה — בדיקה שנייה לאותה תוכנה אינה יוצאת.
  final Set<String> checkingIds = {};

  final Map<String, ({GithubSource source, GithubRelease release})>
      _onlineReleases = {};

  /// המזהה של התוכנה שמורידה כרגע, או `null`. הורדה אחת בכל רגע: כולן
  /// חולקות את אותו רוחב פס, ובמקביל הן רק היו מאטות זו את זו.
  String? downloadingId;
  int? downloadReceived;
  int? downloadTotal;

  _CustomAppDownload? _activeDownload;
  bool get isDownloadActive =>
      _activeDownload != null || downloadingId != null || isDownloadingAll;
  bool get cancelRequested => _activeDownload?.cancelRequested ?? false;

  void cancelDownload() {
    final active = _activeDownload;
    if (active == null || active.cancelRequested) return;
    active.cancelRequested = true;
    notifyListeners();
  }

  /// חשוף לטופס — הוא צריך להביא את רשימת הקבצים של ה-release **לפני**
  /// שהתוכנה נרשמה בכלל.
  GithubAppClient get github => _manager.github;

  /// לאן מגיעה תוכנה מסוג ארכיון.
  String get downloadsDir => _manager.downloadsDir;

  Future<bool> add(AppDescriptor descriptor) async {
    final ok = await _guard(() async {
      await _manager.add(descriptor);
      return true;
    });
    if (ok == true) await load();
    return ok == true;
  }

  Future<bool> update(AppDescriptor descriptor) async {
    _onlineReleases.remove(descriptor.id);
    final sameSource = descriptor.github != null &&
        _isCurrentSource(descriptor.id, descriptor.github!);
    final ok = await _guard(() async {
      await _manager.update(descriptor);
      return true;
    });
    if (ok == true) {
      // תשובה מהרשת שייכת למקור שנבדק, לא למקור החדש.
      if (!sameSource) _forgetOnline(descriptor.id);
      await load();
      // בדיקה של המקור הקודם שחזרה בזמן הטעינה.
      if (!sameSource) _forgetOnline(descriptor.id);
    }
    return ok == true;
  }

  Future<bool> remove(String id) async {
    _onlineReleases.remove(id);
    final ok = await _guard(() async {
      await _manager.remove(id);
      return true;
    });
    if (ok == true) {
      await load();
      _forgetOnline(id);
    }
    return ok == true;
  }

  void _forgetOnline(String id) {
    _onlineReleases.remove(id);
    onlineVersions.remove(id);
    onlineUnavailable.remove(id);
    _onlineFailures.remove(id);
  }

  /// מזיז תוכנה אחת ברשימה. הסדר נשמר ל-`apps/order.json` ונוסע על הכונן
  /// — ראו [CustomAppOrderStore].
  ///
  /// הרשימה שבזיכרון מסודרת **מיד**, ורק אז נכתבת: לחיצה שממתינה לדיסק
  /// נראית תקועה, וטעינה מחדש הייתה סורקת שוב את כל ההתקנות שבמחשב.
  Future<bool> moveApp(int from, int to) async {
    if (from < 0 || from >= apps.length || to < 0 || to >= apps.length) {
      return false;
    }
    if (from == to) return true;

    final next = [...apps];
    next.insert(to, next.removeAt(from));
    apps = next;
    notifyListeners();

    return await _guard(() async {
          await _manager.saveOrder([for (final a in next) a.descriptor.id]);
          return true;
        }) ==
        true;
  }

  /// מעתיק קובץ התקנה אל הכונן. מחזיר את הרשומה שנשמרה, או `null` בכשל.
  Future<StoredInstaller?> attachInstaller(
    String id, {
    required String sourcePath,
    required String version,
  }) async {
    final stored = await _guard(
      () => _manager.attachInstaller(
        id,
        sourcePath: sourcePath,
        version: version,
      ),
    );
    if (stored != null) await load();
    return stored;
  }

  Future<bool> adoptInstallDir(AppDescriptor descriptor, String dir) async {
    final state = await _guard(() => _manager.adoptInstallDir(descriptor, dir));
    if (state == null) return false;
    await load(redetect: descriptor.id);
    return true;
  }

  Future<void> checkOnline(AppDescriptor descriptor) async {
    if (isCheckingAll || isDownloadingAll || isDisposed) return;
    await _checkOnline(descriptor);
  }

  Future<void> _checkOnline(
    AppDescriptor descriptor, {
    bool Function()? isCancelled,
  }) async {
    final source = descriptor.github;
    if (descriptor.sourceKind != AppSourceKind.github || source == null) return;
    if (!checkingIds.add(descriptor.id)) return;
    notifyListeners();
    try {
      final release = await _manager.peekLatestOnline(
        descriptor,
        isCancelled: isCancelled,
      );
      CustomAppDownloadCancelled.check(isCancelled);
      if (!_isCurrentSource(descriptor.id, source)) return;
      onlineUnavailable.remove(descriptor.id);
      _onlineFailures.remove(descriptor.id);
      if (release != null) {
        onlineVersions[descriptor.id] = release.version;
        _onlineReleases[descriptor.id] = (source: source, release: release);
      } else {
        // אין release: הגרסה מהבדיקה הקודמת כבר אינה מאומתת.
        _forgetOnline(descriptor.id);
      }
    } on CustomAppDownloadCancelled {
      rethrow;
    } catch (error) {
      if (!_isCurrentSource(descriptor.id, source)) return;
      onlineUnavailable.add(descriptor.id);
      _onlineReleases.remove(descriptor.id);
      _onlineFailures[descriptor.id] = error;
    } finally {
      checkingIds.remove(descriptor.id);
      if (!isDisposed) notifyListeners();
    }
  }

  bool _isCurrentSource(String id, GithubSource source) => apps.any(
        (app) =>
            app.descriptor.id == id &&
            app.descriptor.sourceKind == AppSourceKind.github &&
            app.descriptor.github == source,
      );

  /// כמה תוכנות כבר נבדקו בסבב "בדיקה לכולן", ומתוך כמה. `null` כשאין סבב.
  int? checkAllDone;
  int? checkAllTotal;
  bool get isCheckingAll => checkAllTotal != null;

  /// האם יש בכלל מה לבדוק ברשת — תוכנה שקובץ ההתקנה שלה הובא ידנית אין לה
  /// מקור מקוון, ולכן כפתור "בדיקה לכולן" אינו קיים כשאין אף אחת כזו.
  bool get hasOnlineSources => _onlineApps.isNotEmpty;

  List<CustomAppView> get _onlineApps => [
        for (final app in apps)
          if (app.descriptor.sourceKind == AppSourceKind.github) app,
      ];

  /// הבדיקה ברשת מצאה גרסה חדשה מזו ששמורה בכונן.
  bool hasNewerOnline(CustomAppView app) {
    final id = app.descriptor.id;
    if (app.descriptor.sourceKind != AppSourceKind.github) return false;
    if (onlineUnavailable.contains(id)) return false;
    final online = onlineVersions[id];
    return online != null &&
        customAppOnlineIsNewer(online, app.storedInstaller?.version);
  }

  /// "עדכון": יש בכונן קובץ התקנה, ולברשת גרסה חדשה ממנו. בלי קובץ בכונן
  /// זו הורדה ראשונה ולא עדכון.
  bool hasOnlineUpdate(CustomAppView app) =>
      app.storedInstaller != null && hasNewerOnline(app);

  /// התוכנות שיש להן ברשת גרסה חדשה מזו שעל הכונן — אלה ואלה בלבד שההורדה
  /// המרוכזת נוגעת בהן.
  List<CustomAppView> get outdatedApps => [
        for (final app in apps)
          if (hasNewerOnline(app)) app,
      ];

  /// בודק ברשת את **כל** התוכנות שיש להן מקור מקוון, במקום ללחוץ על כל
  /// כרטיס בנפרד.
  ///
  /// כשל בבדיקה אינו עוצר את השאר — הוא נספר ומדווח בסיכום, כי במחשב
  /// המנותק "אין רשת" הוא הנורמה ולא שגיאה.
  Future<({int checked, int updates, int failed})> checkAllOnline() async {
    if (isCheckingAll || isDownloadingAll) {
      return (checked: 0, updates: 0, failed: 0);
    }
    final targets = _onlineApps;
    if (targets.isEmpty) return (checked: 0, updates: 0, failed: 0);

    await _checkEach(targets);

    var updates = 0;
    var failed = 0;
    for (final app in targets) {
      if (onlineUnavailable.contains(app.descriptor.id)) {
        failed++;
        continue;
      }
      if (hasNewerOnline(app)) updates++;
    }
    return (checked: targets.length, updates: updates, failed: failed);
  }

  /// סדרתי בכוונה: אלה קריאות API קלות, ובמקביל הן רק היו מסכנות
  /// חסימת-קצב מול הריפו.
  Future<int> _checkEach(
    List<CustomAppView> targets, {
    bool Function()? isCancelled,
  }) async {
    checkAllTotal = targets.length;
    checkAllDone = 0;
    notifyListeners();
    try {
      for (final app in targets) {
        if (isCancelled?.call() ?? false) break;
        try {
          await _checkOnline(app.descriptor, isCancelled: isCancelled);
        } on CustomAppDownloadCancelled {
          break;
        }
        checkAllDone = (checkAllDone ?? 0) + 1;
        notifyListeners();
      }
      return checkAllDone!;
    } finally {
      checkAllTotal = null;
      checkAllDone = null;
      notifyListeners();
    }
  }

  /// כמה תוכנות כבר ירדו בסבב "הורדת כל העדכונים", ומתוך כמה. `null`
  /// כשאין סבב.
  int? downloadAllDone;
  int? downloadAllTotal;
  bool get isDownloadingAll =>
      _activeDownload?.all == true || downloadAllTotal != null;

  /// התקדמות הסבב כולו, כולל החלק של ההורדה שבדרכה — אחרת הפס נשאר
  /// בהתחלה כל עוד התוכנה הראשונה (או היחידה) יורדת.
  double? get downloadAllFraction {
    final total = downloadAllTotal;
    if (total == null || total <= 0) return null;
    final bytes = downloadTotal ?? 0;
    final received = downloadReceived;
    if (received != null && bytes <= 0) return null;
    final current = received == null ? 0.0 : (received / bytes).clamp(0.0, 1.0);
    return (((downloadAllDone ?? 0) + current) / total).clamp(0.0, 1.0);
  }

  bool get canDownloadAll =>
      !isDisposed && !isCheckingAll && !isDownloadActive && checkingIds.isEmpty;

  /// מוריד לכונן את מה שיש לו ברשת גרסה חדשה מזו ששמורה — **ורק אותו**.
  ///
  /// תוכנה שטרם נבדקה בהרצה הזו נבדקת כאן תחילה, אחרת "אין מה להוריד"
  /// היה נאמר על מה שאיש לא בדק. מה שכבר נבדק אינו נבדק שוב — הכרטיס
  /// מציג את אותה תשובה. בדיקה שנכשלה אינה תשובה, ולכן נבדקת שוב: המחשב
  /// שהיה מנותק בבדיקה הקודמת אולי מחובר עכשיו (#414).
  ///
  /// הורדה אחת בכל רגע, מאותה סיבה שב-[download]: כולן חולקות את אותו
  /// רוחב פס, ובמקביל הן רק היו מאטות זו את זו.
  Future<CustomAppsBatchDownloadResult> downloadAllOutdated() async {
    const nothing = (
      checked: 0,
      downloaded: 0,
      failed: 0,
      notChecked: 0,
      cancelled: false,
    );
    if (!canDownloadAll) return nothing;
    final online = _onlineApps;
    if (online.isEmpty) return nothing;

    final active = _CustomAppDownload(all: true);
    bool isCancelled() => active.cancelRequested || isDisposed;
    _activeDownload = active;

    try {
      final unchecked = [
        for (final app in online)
          if (!onlineVersions.containsKey(app.descriptor.id) ||
              onlineUnavailable.contains(app.descriptor.id))
            app,
      ];
      final checkedNow = unchecked.isEmpty
          ? 0
          : await _checkEach(unchecked, isCancelled: isCancelled);
      // מה שהביטול עצר לפני שנבדק אינו נספר כ"נבדק".
      final notReached = {
        for (final app in unchecked.skip(checkedNow)) app.descriptor.id,
      };
      final notChecked = online
          .where((app) => onlineUnavailable.contains(app.descriptor.id))
          .length;
      final checked = online
          .where((app) =>
              !onlineUnavailable.contains(app.descriptor.id) &&
              !notReached.contains(app.descriptor.id))
          .length;
      if (isCancelled()) {
        return (
          checked: checked,
          downloaded: 0,
          failed: 0,
          notChecked: notChecked,
          cancelled: true,
        );
      }

      // כל הורדה מרעננת את הרשימה, ולכן לוקחים ממנה את המזהים מראש.
      final targets = [for (final app in outdatedApps) app.descriptor.id];
      var downloaded = 0;
      var failed = 0;
      var cancelled = false;
      if (targets.isNotEmpty) {
        downloadAllTotal = targets.length;
        downloadAllDone = 0;
        notifyListeners();
      }
      for (final id in targets) {
        if (isCancelled()) {
          cancelled = true;
          break;
        }
        final result = await _download(id, isCancelled);
        if (result.cancelled) {
          cancelled = true;
          break;
        }
        if (result.installer != null) {
          downloaded++;
        } else {
          failed++;
        }
        downloadAllDone = (downloadAllDone ?? 0) + 1;
        notifyListeners();
      }
      return (
        checked: checked,
        downloaded: downloaded,
        failed: failed,
        notChecked: notChecked,
        cancelled: cancelled,
      );
    } finally {
      _activeDownload = null;
      downloadAllTotal = null;
      downloadAllDone = null;
      notifyListeners();
    }
  }

  Future<CustomAppDownloadResult?> download(String id) async {
    if (isDownloadActive || isDisposed) return null;
    final active = _CustomAppDownload(all: false);
    _activeDownload = active;
    try {
      return await _download(id, () => active.cancelRequested || isDisposed);
    } finally {
      _activeDownload = null;
      notifyListeners();
    }
  }

  Future<CustomAppDownloadResult> _download(
    String id,
    bool Function() isCancelled,
  ) async {
    downloadingId = id;
    downloadReceived = null;
    downloadTotal = null;
    notifyListeners();

    final checked = _onlineReleases[id];
    try {
      final result = await _guard<CustomAppDownloadResult>(() async {
            try {
              final installer = await _manager.downloadFromGithub(
                id,
                release: checked?.release,
                releaseSource: checked?.source,
                onProgress: (received, total) {
                  downloadReceived = received;
                  downloadTotal = total;
                  notifyProgress();
                },
                isCancelled: isCancelled,
              );
              return (installer: installer, cancelled: false);
            } on CustomAppDownloadCancelled {
              return (installer: null, cancelled: true);
            }
          }) ??
          (installer: null, cancelled: false);
      if (!result.cancelled) _onlineReleases.remove(id);
      if (result.installer != null) {
        onlineVersions.remove(id);
        await load();
      }
      return result;
    } finally {
      downloadingId = null;
      downloadReceived = null;
      downloadTotal = null;
    }
  }

  /// What [install] would refuse here — asked before it, see
  /// `CustomAppsManager.installPreflight`.
  Future<({bool needsTrust, bool needsHash})?> installPreflight(String id) =>
      _guard(() => _manager.installPreflight(id));

  Future<bool> trustHere(String id) async =>
      await _guard(() async {
        await _manager.trustHere(id);
        return true;
      }) ??
      false;

  Future<bool> recordInstallerHash(String id) async {
    final ok = await _guard(() async {
          await _manager.recordInstallerHash(id);
          return true;
        }) ??
        false;
    if (ok) await load();
    return ok;
  }

  Future<({bool ok, String? copiedPath, String? learnedExeName})> install(
    String id, {
    String? copyToDir,
  }) async {
    final outcome = await _guard(
      () => _manager.install(id, copyToDir: copyToDir),
    );
    isLearning = false;

    final ok = errorMessage == null;
    if (ok) await load(redetect: id);
    notifyListeners();
    return (
      ok: ok,
      copiedPath: outcome?.copiedPath,
      learnedExeName: outcome?.learned?.exeName,
    );
  }

  Future<bool?> launchNeedsTrust(String id) =>
      _guard(() => _manager.launchNeedsTrust(id));

  Future<bool> launch(String id, CustomAppInstallState state) async {
    final ok = await _guard(() async {
      await _manager.launch(id, state);
      return true;
    });
    return ok == true;
  }

  Set<String> _folderIds = const {};

  Set<String> get takenIds => {
        ..._folderIds,
        for (final app in apps) app.descriptor.id,
      };

  // ── מדיה: אייקון וצילומי מסך ──────────────────────────────────────────

  /// נבנה בכל קריאה מחדש ולא נשמר: הוא עולה כלום, והשורש קבוע כל ההרצה.
  CustomAppMedia _mediaOf(String id) => CustomAppMedia(
        appDir: CustomAppStore(mirrorRootDir: _mirrorRootDir).dirFor(id),
      );

  /// חילוץ האייקון מקובץ הרצה. תפר לבדיקות.
  late final ExeIconExtraction _extractIcon;

  /// המזהים שכבר ניסינו למלא להם אייקון בהרצה הזו — אין טעם לחזור על
  /// ניסיון לתוכנה שאין לה אייקון בקובץ.
  final Set<String> _iconAttempts = {};

  bool _fillingIcons = false;

  /// נתיב קובץ ההתקנה ששמור על הכונן, או `null` כשעוד לא הגיע קובץ.
  /// חשוף לטופס: כשהתוכנה אינה מותקנת במחשב הזה — והמצב הזה הוא הנורמה
  /// במחשב המקוון — המתקין הוא הקובץ היחיד שאפשר לחלץ ממנו אייקון.
  String? storedInstallerPathOf(String id) {
    for (final app in apps) {
      if (app.descriptor.id != id) continue;
      final installer = app.storedInstaller;
      if (installer == null) return null;
      return CustomAppStore(mirrorRootDir: _mirrorRootDir)
          .installerPathFor(id, installer);
    }
    return null;
  }

  /// נתיב האייקון, או `null` כשאין. סינכרוני בכוונה — הוא נקרא מתוך
  /// `build`, ו-`Image.file` ממילא מטפל בקובץ שנמחק.
  String? iconPathOf(AppDescriptor descriptor) =>
      _mediaOf(descriptor.id).iconPathOf(descriptor);

  List<String> screenshotPathsOf(AppDescriptor descriptor) =>
      _mediaOf(descriptor.id).screenshotPathsOf(descriptor);

  Map<String, List<String>> _shownScreenshots = const {};

  List<String> shownScreenshotPathsOf(AppDescriptor descriptor) =>
      _shownScreenshots[descriptor.id] ?? const [];

  Future<List<String>> _existingScreenshotsOf(AppDescriptor descriptor) async {
    final existing = <String>[];
    for (final path in screenshotPathsOf(descriptor)) {
      if (await File(path).exists()) existing.add(path);
    }
    return existing;
  }

  /// כותב מחדש את המדיה של תוכנה רשומה. המקורות הם נתיבים מלאים, ומה
  /// שלא נמסר נמחק — ראו `CustomAppsManager.saveMedia`.
  Future<bool> saveMedia(
    String id, {
    String? iconSource,
    List<String> screenshotSources = const [],
  }) =>
      _mediaQueue.run(() async {
        final saved = await _guard(
          () => _manager.saveMedia(
            id,
            iconSource: iconSource,
            screenshotSources: screenshotSources,
          ),
        );
        if (saved == null) return false;
        await load();
        return true;
      });

  /// מאיזה קובץ הרצה אפשר לחלץ אייקון לתוכנה הזו, או `null` כשאין.
  ///
  /// הסדר הוא סדר האיכות: **התוכנה עצמה** כשהיא מותקנת כאן, ואחריה
  /// **המתקין ששמור על הכונן** — שנושא כמעט תמיד את אותו אייקון, והוא
  /// הקובץ היחיד שקיים במחשב המקוון, שבו התוכנה כלל אינה מותקנת.
  String? iconSourceExeOf(CustomAppView app) {
    if (app.installed?.launchPath case final path?) return path;
    final stored = storedInstallerPathOf(app.descriptor.id);
    if (stored != null && p.extension(stored).toLowerCase() == '.exe') {
      return stored;
    }
    return null;
  }

  /// ממלא אייקון לתוכנות שאין להן אחד — **ברירת המחדל, בלי שהמשתמש יבקש**.
  ///
  /// שקט לחלוטין: האייקון הוא קישוט, וכשל בחילוץ אינו שגיאה שמישהו צריך
  /// לראות. [readOnly] עוצר לגמרי — השמירה כותבת אל הכונן.
  Future<void> fillMissingIcons({bool readOnly = false}) async {
    if (readOnly || _fillingIcons) return;
    _fillingIcons = true;
    var filled = false;
    try {
      for (final app in apps) {
        if (await _fillIcon(app)) filled = true;
      }
    } finally {
      _fillingIcons = false;
    }
    if (filled) await load();
  }

  Future<bool> _saveFilledIcon(String id, String extracted) async {
    final live = apps.where((a) => a.descriptor.id == id).firstOrNull;
    if (live == null ||
        live.descriptor.iconFile != null ||
        !live.descriptor.autoIcon) {
      return false;
    }
    await _manager.saveMedia(
      id,
      iconSource: extracted,
      screenshotSources: screenshotPathsOf(live.descriptor),
    );
    return true;
  }

  Future<bool> _fillIcon(CustomAppView app) async {
    final descriptor = app.descriptor;
    // אייקון שכבר יש, או משתמש שהסיר אחד במפורש — לא נוגעים.
    if (descriptor.iconFile != null || !descriptor.autoIcon) return false;
    if (!_iconAttempts.add(descriptor.id)) return false;

    final source = iconSourceExeOf(app);
    if (source == null) return false;
    final extracted = await _extractIcon(source);
    if (extracted == null) return false;

    try {
      return await _mediaQueue
          .run(() => _saveFilledIcon(descriptor.id, extracted));
    } catch (e) {
      AppLogger.instance.warn('שמירת האייקון של ${descriptor.id} נכשלה: $e');
      return false;
    }
  }

  // ── קטגוריות ──────────────────────────────────────────────────────────

  /// איזו רשימה מוצגת. נשמר בקונטרולר ולא במסך, כדי שיציאה ללשונית אחרת
  /// וחזרה לא יאפסו את הקטגוריה שנבחרה — המסך עצמו נשאר בעץ.
  CustomAppsPage page = CustomAppsPage.all;

  /// הקטגוריה הפתוחה, כש-[page] הוא `category`.
  String? openCategorySlug;

  CustomAppCategory? get openCategory {
    final slug = openCategorySlug;
    if (slug == null) return null;
    for (final category in categories) {
      if (category.slug == slug) return category;
    }
    return null;
  }

  void showAllApps() {
    page = CustomAppsPage.all;
    openCategorySlug = null;
    notifyListeners();
  }

  void showCategory(String slug) {
    page = CustomAppsPage.category;
    openCategorySlug = slug;
    notifyListeners();
  }

  void showUncategorized() {
    page = CustomAppsPage.uncategorized;
    openCategorySlug = null;
    notifyListeners();
  }

  Set<String> get _knownSlugs => {for (final c in categories) c.slug};

  List<CustomAppView> appsIn(String slug) => [
        for (final app in apps)
          if (app.descriptor.categorySlugs.contains(slug)) app,
      ];

  /// מה שאינו שייך לשום קטגוריה **קיימת**. שיוך לקטגוריה שנמחקה מכונן
  /// אחר נחשב כאן כאילו אינו — אחרת התוכנה הייתה נעלמת מכל הרשימות.
  List<CustomAppView> get uncategorizedApps {
    final known = _knownSlugs;
    return [
      for (final app in apps)
        if (!app.descriptor.categorySlugs.any(known.contains)) app,
    ];
  }

  /// מה שמוצג כרגע, לפי [page].
  List<CustomAppView> get visibleApps => switch (page) {
        CustomAppsPage.all => apps,
        CustomAppsPage.uncategorized => uncategorizedApps,
        CustomAppsPage.category =>
          openCategorySlug == null ? apps : appsIn(openCategorySlug!),
      };

  /// שם הקטגוריה לפי slug, או ה-slug עצמו כשאינה מוכרת — כך תגית של
  /// קטגוריה שהגיעה מכונן אחר עדיין אומרת משהו.
  String categoryName(String slug) {
    for (final category in categories) {
      if (category.slug == slug) return category.name;
    }
    return slug;
  }

  /// מוסיף קטגוריה חדשה ומחזיר את ה-slug שלה, או `null` בכשל.
  Future<String?> addCategory(String name, {String description = ''}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final slug = CustomAppCategory.slugFor(trimmed, taken: _knownSlugs);

    final ok = await _guard(() async {
      await _manager.saveCategories([
        ...categories,
        CustomAppCategory(
          slug: slug,
          name: trimmed,
          description: description.trim(),
        ),
      ]);
      return true;
    });
    if (ok != true) return null;
    await load();
    return slug;
  }

  /// שינוי שם או תיאור. ה-slug **אינו** משתנה — הוא רשום על התוכנות
  /// עצמן, ושינויו היה מנתק את כולן מהקטגוריה.
  Future<bool> renameCategory(
    String slug, {
    required String name,
    String? description,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;

    final ok = await _guard(() async {
      await _manager.saveCategories([
        for (final category in categories)
          if (category.slug == slug)
            category.copyWith(name: trimmed, description: description?.trim())
          else
            category,
      ]);
      return true;
    });
    if (ok == true) await load();
    return ok == true;
  }

  /// מסיר קטגוריה ומנתק ממנה את כל התוכנות. **אינו מסיר תוכנות** —
  /// הן פשוט חוזרות ל"ללא קטגוריה".
  Future<bool> removeCategory(String slug) async {
    final ok = await _guard(() async {
      await _manager.removeCategory(slug);
      return true;
    });
    if (ok != true) return false;
    if (openCategorySlug == slug) {
      page = CustomAppsPage.all;
      openCategorySlug = null;
    }
    await load();
    return true;
  }

  /// מריץ פעולה, מסמן עסוק, ולוכד את ההודעה המתורגמת של החבילה.
  Future<T?> _guard<T>(Future<T> Function() action) async {
    _busyCount++;
    errorMessage = null;
    notifyListeners();
    try {
      return await action();
    } on AppDescriptorException catch (e) {
      // ההודעה כבר מתורגמת ומסבירה בדיוק מה לא בסדר — מוצגת כמות שהיא.
      errorMessage = e.message;
      return null;
    } catch (e) {
      AppLogger.instance.warn('פעולה על תוכנה מותאמת נכשלה: $e');
      errorMessage = describeFailure(e);
      return null;
    } finally {
      _busyCount--;
      notifyListeners();
    }
  }
}
