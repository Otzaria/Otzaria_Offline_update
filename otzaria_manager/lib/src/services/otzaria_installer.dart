import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../models/otzaria_install_state.dart';
import '../models/otzaria_release.dart';
import '../models/otzaria_update_check_result.dart';
import '../otzaria_user_error.dart';
import 'installed_version_reader.dart';
import 'otzaria_app_locator.dart';
import 'running_otzaria_locator.dart';
import 'windows_exe_version_reader.dart';

/// נזרק כשהמשתמש ביטל את ההורדה. חריג נפרד ולא [StateError], כדי שהקורא
/// יוכל להבחין בין בחירה של המשתמש לכשל אמיתי.
class OtzariaDownloadCancelled implements Exception {
  const OtzariaDownloadCancelled();

  @override
  String toString() => AppL10n.strings.appDomain.downloadCancelled;
}

/// המשתמש ביטל את **ההתקנה** באשף של המתקין (או סירב ל-UAC). כמו
/// [OtzariaDownloadCancelled] — בחירה, לא כשל, ולכן הממשק לא מציג שגיאה.
class OtzariaInstallCancelled implements Exception {
  const OtzariaInstallCancelled();

  @override
  String toString() => AppL10n.strings.appDomain.installCancelledByUser;
}

/// ההתקנה הסתיימה, אבל אוצריא לא נמצאה — התיקון הוא בחירת התיקייה ידנית.
class OtzariaInstallNotDetected extends OtzariaUserError {
  OtzariaInstallNotDetected(super.message);
}

/// האשף הופעל, התהליך שהרצנו חזר, וההתקנה עדיין לא נראית על הדיסק — ראו
/// [OtzariaInstaller.wizardDetectTimeout]. גם זה אינו כשל: המשתמש עוד
/// באמצע, והממשק אומר לו ללחוץ "בדיקה מחדש" כשיסיים.
class OtzariaWizardStillOpen implements Exception {
  const OtzariaWizardStillOpen({this.setupExited = false});

  final bool setupExited;

  @override
  String toString() => setupExited
      ? AppL10n.strings.appDomain.wizardEndedWithoutInstall
      : AppL10n.strings.appDomain.wizardStillOpen;
}

/// איך הסתיימה הרצת המתקין עם האשף — ראו
/// [OtzariaInstaller.wizardOutcomeFor].
enum OtzariaWizardOutcome { finished, relaunched, cancelled, failed }

enum OtzariaWindowsInstallScope { currentUser, allUsers, portable }

typedef _ExeSnapshot = ({
  String path,
  String? version,
  int size,
  DateTime modified,
});

/// מוריד את חבילת ההתקנה של אוצריא ומתקין אותה לתוך תיקייה נתונה, בשקט,
/// לפי הפלטפורמה:
///
/// * **Windows** — installer של Inno Setup (נבדק ידנית מול גרסה אמיתית
///   מה-releases), מורץ עם דגלי שקט ו-`/DIR=`.
/// * **macOS** — ארכיון `otzaria-macos.zip` (או `.dmg` כגיבוי) שבתוכו חבילת
///   `.app`; מחולץ/מועתק לתיקיית ההתקנה ומחליף שם התקנה קודמת. אין ב-macOS
///   "installer שרץ" בכלל — התקנה היא העתקת bundle, וזה בדיוק מה שנעשה כאן.
///
/// **קובץ ההתקנה עצמו נשמר לצמיתות** תחת [cacheDir] (לא ב-temp, ולא נמחק
/// אחרי ההתקנה) — לפי סדר העבודה המבוקש: בכל כניסה, קודם בודקים אם יש כבר
/// עותק מעודכן בתיקיית ה-cache (ומורידים רק אם אין/ישן), ורק אז בודקים אם
/// המחשב עצמו (ההתקנה בפועל) מעודכן מול מה שב-cache. זה גם נותן
/// חוסן-אופליין חינם: אם ההורדה מ-GitHub נכשלת (או שאין רשת), עדיין אפשר
/// להתקין/לשחזר מהעותק השמור, ואפשר גם להעתיק את תיקיית ה-cache למחשב אחר
/// כדי לשכפל שם את אותה גרסה בלי אינטרנט.
///
/// חשוב (Windows): מבוסס על הנחה מאומתת (strings + innoextract על installer
/// אמיתי) ש-Inno Setup הוא ה-framework, ולכן דגלי השקט (/VERYSILENT וכו')
/// ונתיב ההתקנה (/DIR=) הם דגלי Inno Setup הסטנדרטיים. אם המפתח (Sivan22)
/// יחליף framework בעתיד, הדגלים האלה יפסיקו לעבוד ויהיה צריך לעדכן.
class OtzariaInstaller {
  OtzariaInstaller({
    required this.cacheDir,
    http.Client? httpClient,
    OtzariaAppLocator? appLocator,
    InstalledVersionReader? versionReader,
    this.connectTimeout = const Duration(seconds: 20),
    this.stallTimeout = const Duration(seconds: 30),
    this.pollInterval = const Duration(seconds: 2),
    this.relaunchedSetupTimeout = const Duration(minutes: 30),
    Future<bool?> Function(
      String installerPath,
      Duration timeout,
      bool Function() isCancelled,
    )? waitForRelaunchedSetup,
    bool Function()? isElevated,
  })  : _isElevated = isElevated ?? (() => WindowsElevation.isElevated),
        _waitForRelaunchedSetup =
            waitForRelaunchedSetup ?? RunningOtzariaLocator.waitForImageToExit,
        _httpClient = httpClient ?? http.Client(),
        _appLocator = appLocator ?? const OtzariaAppLocator(),
        _versionReader = versionReader ?? const WindowsExeVersionReader();

  /// זמן קצוב לפתיחת החיבור, ולשקט בין צ'אנקים. בלעדיהם הורדת ה-installer
  /// (~70MB) הייתה יכולה להישאר תלויה לנצח על חיבור שנפל באמצע, והמשתמש היה
  /// רואה מד התקדמות קפוא בלי שגיאה. ניתנים לשינוי מהגדרות הלאנצ'ר.
  Duration connectTimeout;
  Duration stallTimeout;
  final Duration pollInterval;
  final Duration relaunchedSetupTimeout;
  final bool Function() _isElevated;
  final Future<bool?> Function(
    String installerPath,
    Duration timeout,
    bool Function() isCancelled,
  ) _waitForRelaunchedSetup;

  /// התיקייה שבה נשמר קובץ ההתקנה עצמו לצמיתות, תחת תת-תיקייה לפי tag
  /// (למשל `<cacheDir>/v1.2.3/OtzariaSetup.exe`) — לא temp, לא נמחק.
  final String cacheDir;

  final http.Client _httpClient;
  final OtzariaAppLocator _appLocator;

  /// משמש רק את אשף ההתקנה ב-Windows, ולכן זו ברירת המחדל.
  final InstalledVersionReader _versionReader;

  /// כמה להמתין להופעת קובץ ההרצה אחרי שה-installer הוחזר. ראו
  /// [_runSilentInstall] — ב-Inno Setup התהליך שמריצים עשוי להסתיים לפני
  /// שההתקנה בפועל הסתיימה.
  static const Duration defaultAppAppearTimeout = Duration(minutes: 3);

  /// שם תיקיית ה-staging שנוצרת **בתוך** תיקיית ההתקנה בזמן התקנה ב-macOS.
  /// בתוך תיקיית ההתקנה בכוונה — כדי שההעברה של ה-`.app` הגמור למקומו תהיה
  /// `rename` באותו volume (אטומי ומיידי) ולא העתקה של 70MB+ בין דיסקים.
  static const String _macStagingDirName = '.otzaria-install-staging';

  /// שם תיקיית הגיבוי של ההתקנה הקודמת, בזמן ההחלפה בלבד. מאפשרת לשחזר את
  /// ההתקנה הקודמת אם הכנסת החדשה נכשלה באמצע — במקום להישאר בלי כלום.
  static const String _macPreviousDirName = '.otzaria-previous';

  /// מוודא שקובץ ההתקנה של [release] קיים ב-[cacheDir] (מוריד אם חסר, או
  /// אם קובץ קיים אך בגודל שגוי — ככל הנראה הורדה קודמת שנקטעה), בלי
  /// לגעת בהתקנה בפועל. שימושי כדי להפריד "לוודא שיש עותק עדכני מקומי"
  /// מ"להתקין את מה שיש מקומית", כמו שהתבקש.
  ///
  /// מחזיר את הנתיב לקובץ ההתקנה המקומי (מה-cache).
  Future<String> ensureCached({
    required OtzariaRelease release,
    void Function(int received, int total)? onDownloadProgress,
    bool Function()? isCancelled,
  }) =>
      ensureAssetCached(
        tagName: release.tagName,
        assetName: release.installerAssetName,
        downloadUrl: release.installerDownloadUrl,
        sizeBytes: release.installerSizeBytes,
        sha256: release.installerSha256,
        onDownloadProgress: onDownloadProgress,
        isCancelled: isCancelled,
      );

  static String cacheSegment(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\x00-\x1f/\\:*?"<>|]'), '_');
    return RegExp(r'^[. ]*$').hasMatch(cleaned) ? '_' : cleaned;
  }

  /// כמו [ensureCached], אבל לאסט כלשהו של אותו release — כלומר גם לחבילת
  /// ה-FULL, שיושבת באותה תיקיית tag לצד המתקין הרגיל.
  Future<String> ensureAssetCached({
    required String tagName,
    required String assetName,
    required String downloadUrl,
    required int sizeBytes,
    String? sha256,
    void Function(int received, int total)? onDownloadProgress,
    bool Function()? isCancelled,
  }) async {
    final releaseCacheDir = p.join(cacheDir, cacheSegment(tagName));
    final cachedInstallerPath = p.join(
      releaseCacheDir,
      cacheSegment(assetName),
    );
    final cachedFile = File(cachedInstallerPath);

    var alreadyCached =
        await cachedFile.exists() && await cachedFile.length() == sizeBytes;
    if (alreadyCached &&
        sha256 != null &&
        !_hasVerifiedMark(cachedFile, sha256)) {
      final markBefore = _verifiedMark(cachedFile, sha256);
      if (await sha256OfFile(cachedFile.path) != sha256.toLowerCase()) {
        alreadyCached = false;
        await cachedFile.delete();
        _clearVerifiedMark(cachedFile);
      } else {
        if (markBefore != null &&
            _verifiedMark(cachedFile, sha256) == markBefore) {
          _writeVerifiedMark(cachedFile, sha256);
        }
      }
    }

    if (!alreadyCached) {
      // ביטול לפני כל שינוי בדיסק: יצירת התיקייה עצמה היא כבר עקבות שהמסלול
      // הזה משאיר אחריו.
      _throwIfCancelled(isCancelled);
      await Directory(releaseCacheDir).create(recursive: true);
      await _download(
        url: downloadUrl,
        destinationPath: cachedInstallerPath,
        expectedSizeBytes: sizeBytes,
        expectedSha256: sha256,
        onProgress: onDownloadProgress,
        isCancelled: isCancelled,
      );
    }

    return cachedInstallerPath;
  }

  /// SHA-256 של קובץ מחוץ ל-isolate של הממשק. אפליקציה שיש לה מימוש נייטיבי
  /// מציבה כאן אותו; ברירת המחדל היא Dart טהור.
  static Future<String> Function(String path) sha256OfFile = _pureSha256OfFile;

  static Future<String> _pureSha256OfFile(String path) => Isolate.run(
        () async =>
            (await crypto.sha256.bind(File(path).openRead()).first).toString(),
      );

  // `sha256|גודל|זמן-שינוי` ברגע האימות. עותק שלא השתנה אינו נקרא שוב בכל
  // סנכרון מקוון; ההתקנה עצמה כן מחשבת hash מחדש.
  /// The sidecar that records a passing hash; the mirror sweep keeps it.
  static String verifiedMarkPath(String installerPath) =>
      '$installerPath.verified';

  static String? _verifiedMark(File file, String digest) {
    try {
      final stat = file.statSync();
      return '${digest.toLowerCase()}|${stat.size}|'
          '${stat.modified.microsecondsSinceEpoch}';
    } catch (_) {
      return null;
    }
  }

  static bool _hasVerifiedMark(File file, String digest) {
    final expected = _verifiedMark(file, digest);
    if (expected == null) return false;
    try {
      return File(verifiedMarkPath(file.path)).readAsStringSync().trim() ==
          expected;
    } catch (_) {
      return false;
    }
  }

  static void _writeVerifiedMark(File file, String digest) {
    final mark = _verifiedMark(file, digest);
    if (mark == null) return;
    try {
      File(verifiedMarkPath(file.path)).writeAsStringSync(mark);
    } catch (_) {}
  }

  static void _clearVerifiedMark(File file) {
    try {
      File(verifiedMarkPath(file.path)).deleteSync();
    } catch (_) {}
  }

  Future<void> _verifyInstallerDigest(
    OtzariaRelease release,
    String installerPath,
  ) async {
    final expected = release.installerSha256;
    if (expected == null) return;
    if (await sha256OfFile(installerPath) != expected.toLowerCase()) {
      throw OtzariaUserError(AppL10n.strings.appDomain.installerDigestMismatch);
    }
  }

  /// מתקין קובץ התקנה **שכבר נמצא בדיסק** — בלי לגעת ברשת בכלל. זה המסלול
  /// היחיד: ההורדה נעשית מראש אל המראה המקומית ([ensureCached] דרך
  /// `OtzariaAppMirror`), וההתקנה קוראת משם, גם במחשב בלי אינטרנט. אין כאן
  /// "הורד והתקן" בצעד אחד בכוונה — ראו AGENTS.md §1.
  ///
  /// [installDir] הוא פרמטר חובה ואין לו ברירת מחדל בכוונה: תיקייה משלנו
  /// כברירת מחדל היא בדיוק הבאג שהיה כאן — לאנצ'ר שרץ מכונן נייד התקין את
  /// אוצריא אל הכונן, וכל ההתקנה נסעה איתו במקום להישאר על המחשב. מי
  /// שמחליט לאן מתקינים הוא [OtzariaManager.update].
  ///
  /// [installerKind] נמסר במפורש כשמתקינים אסט שאינו המתקין הרגיל — חבילת
  /// ה-FULL עשויה להיות מסוג אחר (zip מול dmg ב-macOS). ברירת המחדל היא
  /// הסוג של ה-release עצמו.
  /// [installDir] הוא `null` כשמתקינים **התקנה חדשה בווינדוס**: אז לא נמסר
  /// `/DIR=` בכלל, והמתקין מתקין לברירת המחדל שלו — ראו [windowsSilentArgs].
  /// במסלול הזה [locateInstalled] הוא שמוצא לאן זה הלך, והוא חובה. ב-macOS
  /// אין "ברירת מחדל של מתקין" (ההתקנה היא העתקת bundle), ולכן שם התיקייה
  /// נדרשת תמיד.
  Future<OtzariaInstallState> installFromFile({
    required OtzariaRelease release,
    required String installerPath,
    required String? installDir,
    Future<OtzariaInstallState?> Function()? locateInstalled,
    OtzariaInstallerKind? installerKind,
    Duration appAppearTimeout = defaultAppAppearTimeout,
  }) async {
    if (installerKind == null) {
      await _verifyInstallerDigest(release, installerPath);
    }
    if (installDir != null) await Directory(installDir).create(recursive: true);

    final OtzariaInstallState installed;
    switch (installerKind ?? release.installerKind) {
      case OtzariaInstallerKind.windowsSetupExe:
        await _runSilentInstall(installerPath, installDir);
        installed = await _findInstalled(
          release: release,
          installDir: installDir,
          locateInstalled: locateInstalled,
          timeout: appAppearTimeout,
        );
      case OtzariaInstallerKind.macAppZip:
        installed = await _installMacAppState(
          release: release,
          installDir: _requireInstallDir(installDir),
          stageApp: (stagingDir) => _extractZipTo(installerPath, stagingDir),
        );
      case OtzariaInstallerKind.macAppDmg:
        installed = await _installMacAppState(
          release: release,
          installDir: _requireInstallDir(installDir),
          stageApp: (stagingDir) => _copyAppFromDmg(installerPath, stagingDir),
        );
    }

    return installed;
  }

  Future<OtzariaInstallState> installWithWizard({
    required OtzariaRelease release,
    required String installerPath,
    required Future<OtzariaInstallState?> Function(
      bool Function(OtzariaInstallState candidate) accept,
    ) locateInstalled,
    String? installDir,
    bool cleanInstall = false,
    Duration detectTimeout = wizardDetectTimeout,
    void Function()? onSetupContinuesElsewhere,
    bool Function()? isWaitCancelled,
  }) async {
    await _verifyInstallerDigest(release, installerPath);
    final logPath = p.join(
      Directory.systemTemp.path,
      'otzaria-install-$pid.log',
    );
    final previousExe = await _exeSnapshotIn(installDir);
    final previousVersion = previousExe?.version;
    // שארית בתיקיית ברירת המחדל לא קובעת היקף להתקנה נקייה.
    final scope = cleanInstall
        ? OtzariaWindowsInstallScope.currentUser
        : windowsInstallScopeOf(installDir);
    final modernUpgrade =
        previousVersion != null && !_isOlderBase(previousVersion, '0.9.88');
    final result = await Process.run(installerPath, [
      if (installDir != null) '/DIR=$installDir',
      '/NOLAUNCH=1',
      // Explicit scope prevents 0.9.88+ upgrades from relaunching silently.
      if (cleanInstall) ...cleanInstallWizardArgs,
      if (!cleanInstall &&
          (modernUpgrade || _isElevated()) &&
          scope == OtzariaWindowsInstallScope.currentUser)
        '/CURRENTUSER',
      if (modernUpgrade && scope == OtzariaWindowsInstallScope.allUsers)
        '/ALLUSERS',
      '/LOG=$logPath',
    ]);

    var outcome = wizardOutcomeFor(result.exitCode);
    // מעבר בין "רק בשבילי" ל"לכל המשתמשים" משגר את האשף מחדש וסוגר את הנוכחי בקוד 2.
    if (result.exitCode == 2 &&
        await _waitForRelaunchedSetup(
              installerPath,
              Duration.zero,
              () => true,
            ) !=
            null) {
      outcome = OtzariaWizardOutcome.relaunched;
    }
    switch (outcome) {
      case OtzariaWizardOutcome.cancelled:
        _deleteQuietly(logPath);
        throw const OtzariaInstallCancelled();
      case OtzariaWizardOutcome.failed:
        final details = _installFailureOutput(result, logPath);
        _deleteQuietly(logPath);
        throw OtzariaUserError(
          AppL10n.strings.appDomain.installerExitCode(result.exitCode, details),
        );
      case OtzariaWizardOutcome.finished:
        _deleteQuietly(logPath);
      case OtzariaWizardOutcome.relaunched:
        onSetupContinuesElsewhere?.call();
        final relaunchedFinished = await _waitForRelaunchedSetup(
          installerPath,
          relaunchedSetupTimeout,
          isWaitCancelled ?? () => false,
        );
        if (relaunchedFinished == false) throw const OtzariaWizardStillOpen();
        _deleteQuietly(logPath);
    }

    final staleVersion = previousVersion != null &&
            _isOlderBase(previousVersion, release.tagName)
        ? previousVersion
        : null;

    final unconfirmedExe =
        outcome == OtzariaWizardOutcome.relaunched ? previousExe : null;

    bool isStale(String launchPath) {
      if (staleVersion != null) {
        final version = _readVersionQuietly(launchPath);
        if (version == null || _isOlderBase(version, release.tagName)) {
          return true;
        }
      }
      if (unconfirmedExe == null) return false;
      final version = _readVersionQuietly(launchPath);
      return version == null ||
          _isOlderBase(version, release.tagName) ||
          _isUnchanged(launchPath, version, unconfirmedExe);
    }

    Future<OtzariaInstallState?> locate() async {
      if (installDir != null) {
        final launchPath = await _appLocator.findIn(installDir);
        if (launchPath != null && !isStale(launchPath)) {
          return OtzariaInstallState(
            installedTagName: release.tagName,
            installDir: installDir,
            launchPath: launchPath,
          );
        }
      }
      final found = await locateInstalled(
        (candidate) => !isStale(candidate.launchPath),
      );
      return found != null && isStale(found.launchPath) ? null : found;
    }

    final found = await _pollForInstalled(locate, detectTimeout);
    if (found == null) throw const OtzariaWizardStillOpen(setupExited: true);

    return OtzariaInstallState(
      installedTagName: release.tagName,
      installDir: found.installDir,
      launchPath: found.launchPath,
      appVersion: found.appVersion,
    );
  }

  /// After the wizard exits: short, because it covers only the gap until the exe
  /// lands — a relaunched setup is waited for separately.
  static const Duration wizardDetectTimeout = Duration(seconds: 20);

  static OtzariaWizardOutcome wizardOutcomeFor(int exitCode) =>
      switch (exitCode) {
        0 => OtzariaWizardOutcome.finished,
        1 => OtzariaWizardOutcome.relaunched,
        2 || 5 || _uacRefusedExitCode => OtzariaWizardOutcome.cancelled,
        _ => OtzariaWizardOutcome.failed,
      };

  /// ההתקנה שנוצרה — לפי התיקייה שכפינו, או לפי זיהוי כשלא כפינו.
  Future<OtzariaInstallState> _findInstalled({
    required OtzariaRelease release,
    required String? installDir,
    required Future<OtzariaInstallState?> Function()? locateInstalled,
    required Duration timeout,
  }) async {
    if (installDir != null) {
      final launchPath = await _waitForInstalledApp(
        installDir: installDir,
        timeout: timeout,
      );
      return OtzariaInstallState(
        installedTagName: release.tagName,
        installDir: installDir,
        launchPath: launchPath,
      );
    }

    if (locateInstalled == null) {
      throw ArgumentError.notNull('locateInstalled');
    }
    final found = await _pollForInstalled(locateInstalled, timeout);
    if (found == null) {
      throw OtzariaInstallNotDetected(
        AppL10n.strings.appDomain.installNotDetectedAnywhere(timeout.inSeconds),
      );
    }
    // התג של ה-release ולא הגרסה שנקראה מה-exe: זה מה שהמסלול עם `/DIR=`
    // שומר, ו-`_verifyStoredState` קורא מהדיסק בבדיקה הבאה בכל מקרה.
    return OtzariaInstallState(
      installedTagName: release.tagName,
      installDir: found.installDir,
      launchPath: found.launchPath,
      appVersion: found.appVersion,
    );
  }

  Future<OtzariaInstallState?> _pollForInstalled(
    Future<OtzariaInstallState?> Function() locateInstalled,
    Duration timeout,
  ) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final found = await locateInstalled();
      if (found != null) return found;
      if (!DateTime.now().isBefore(deadline)) return null;
      await Future<void>.delayed(pollInterval);
    }
  }

  String _requireInstallDir(String? installDir) {
    if (installDir == null) throw ArgumentError.notNull('installDir');
    return installDir;
  }

  Future<OtzariaInstallState> _installMacAppState({
    required OtzariaRelease release,
    required String installDir,
    required Future<void> Function(String stagingDir) stageApp,
  }) async {
    final launchPath = await _installMacApp(
      installDir: installDir,
      stageApp: stageApp,
    );
    return OtzariaInstallState(
      installedTagName: release.tagName,
      installDir: installDir,
      launchPath: launchPath,
    );
  }

  /// מוחק תתי-תיקיות cache של גרסאות שאינן ב-[keepTagNames], כדי שהתיקייה
  /// לא תצטבר בלי גבול על הכונן הנייד. נקרא אחרי התקנה מוצלחת ואחרי סנכרון
  /// המראה.
  Future<void> pruneCacheExcept({required Set<String> keepTagNames}) async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return;
    try {
      await for (final entry in dir.list()) {
        if (entry is Directory &&
            !keepTagNames.map(cacheSegment).contains(p.basename(entry.path))) {
          await entry.delete(recursive: true);
        }
      }
    } catch (_) {
      // ניקוי best-effort — כישלון כאן לא אמור לחסום את ההתקנה שכבר הצליחה.
    }
  }

  Future<void> _download({
    required String url,
    required String destinationPath,
    required int expectedSizeBytes,
    String? expectedSha256,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final result = await downloadFile(
      client: _httpClient,
      url: url,
      destinationPath: destinationPath,
      expectedSize: expectedSizeBytes,
      connectTimeout: connectTimeout,
      stallTimeout: stallTimeout,
      onProgress: onProgress,
      checkCancelled: () => _throwIfCancelled(isCancelled),
      keepPartialOnCancel: true,
      calculateSha256: expectedSha256 != null,
      statusError: (status) => OtzariaUserError(
        AppL10n.strings.appDomain.installerDownloadFailed(status),
      ),
      sizeError: (actual, expected) => OtzariaUserError(
        AppL10n.strings.appDomain.installerSizeMismatch(actual, expected),
      ),
    );
    if (expectedSha256 != null &&
        result.sha256 != expectedSha256.toLowerCase()) {
      await File(destinationPath).delete();
      throw OtzariaUserError(AppL10n.strings.appDomain.installerDigestMismatch);
    }
    if (expectedSha256 != null) {
      _writeVerifiedMark(File(destinationPath), expectedSha256);
    }
  }

  // ---------------------------------------------------------------- Windows

  /// `Flags: unchecked` in otzaria.iss: a silent fresh install gets no shortcut
  /// without `/MERGETASKS`, while an update must not recreate a deleted one.
  static const String _desktopIconTask = 'desktopicon';

  static List<String> windowsSilentArgs({
    required String? installDir,
    required String logPath,
    OtzariaWindowsInstallScope scope = OtzariaWindowsInstallScope.currentUser,
  }) =>
      [
        '/VERYSILENT',
        '/SUPPRESSMSGBOXES',
        '/NORESTART',
        '/NOLAUNCH=1',
        if (installDir != null) '/DIR=$installDir',
        if (scope == OtzariaWindowsInstallScope.portable) '/PORTABLE',
        if (scope == OtzariaWindowsInstallScope.allUsers) '/ALLUSERS',
        if (scope == OtzariaWindowsInstallScope.currentUser) '/CURRENTUSER',
        if (installDir == null && scope != OtzariaWindowsInstallScope.portable)
          '/MERGETASKS=$_desktopIconTask',
        '/LOG=$logPath',
      ];

  /// `/CURRENTUSER` מונע מ-`InitializeSetup` לשגר את עצמו (כולל UAC) בגלל
  /// שאריות ישנות; `resetsettings` מסומנת באשף, והמשתמש יכול להסיר את הסימון.
  static const List<String> cleanInstallWizardArgs = [
    '/CURRENTUSER',
    '/MERGETASKS=resetsettings',
  ];

  static const String portableMarkerFileName = 'portable.marker';
  static const String systemInstallMarkerFileName = 'system_install.marker';

  static const String legacySystemInstallDir = r'C:\אוצריא';
  static const int _uacRefusedExitCode = 1223;

  static OtzariaWindowsInstallScope windowsInstallScopeOf(
    String? installDir, {
    Map<String, String>? environment,
  }) {
    if (installDir == null) return OtzariaWindowsInstallScope.currentUser;
    if (File(p.join(installDir, portableMarkerFileName)).existsSync()) {
      return OtzariaWindowsInstallScope.portable;
    }
    if (File(p.join(installDir, systemInstallMarkerFileName)).existsSync() ||
        p.windows.equals(installDir, legacySystemInstallDir)) {
      return OtzariaWindowsInstallScope.allUsers;
    }
    final env = environment ?? Platform.environment;
    final programFilesRoots = [
      env['ProgramFiles'],
      env['ProgramFiles(x86)'],
      env['ProgramW6432'],
    ].whereType<String>().where((root) => root.isNotEmpty);
    return programFilesRoots.any((root) => p.windows.isWithin(root, installDir))
        ? OtzariaWindowsInstallScope.allUsers
        : OtzariaWindowsInstallScope.currentUser;
  }

  Future<void> _runSilentInstall(
    String installerPath,
    String? installDir,
  ) async {
    final logPath = p.join(
      Directory.systemTemp.path,
      'otzaria-install-$pid.log',
    );
    final args = windowsSilentArgs(
      installDir: installDir,
      logPath: logPath,
      scope: windowsInstallScopeOf(installDir),
    );

    final result = await Process.run(installerPath, args);
    if (result.exitCode == _uacRefusedExitCode) {
      _deleteQuietly(logPath);
      throw const OtzariaInstallCancelled();
    }
    if (result.exitCode != 0) {
      final details = _installFailureOutput(result, logPath);
      _deleteQuietly(logPath);
      throw OtzariaUserError(
        AppL10n.strings.appDomain.installerExitCode(result.exitCode, details),
      );
    }
    _deleteQuietly(logPath);
  }

  /// כמה שורות מסוף לוג ה-Inno נכנסות להודעת השגיאה.
  static const int _installLogTailLines = 40;

  /// מה שיש לומר על כישלון התקנה. `stdout`/`stderr` של מתקין שקט **ריקים
  /// תמיד**, ולכן "קוד יציאה 5" לבדו לא אומר דבר; לוג ה-Inno הוא זה שאומר
  /// אם הקובץ היה נעול, אם נגמר המקום או אם ההרשאות חסרות.
  String _installFailureOutput(ProcessResult result, String logPath) {
    final tail = _readLogTail(logPath);
    if (tail != null) return AppL10n.strings.appDomain.installerLogTail(tail);
    return 'stdout: ${result.stdout}\nstderr: ${result.stderr}';
  }

  String? _readLogTail(String logPath) {
    try {
      final file = File(logPath);
      if (!file.existsSync()) return null;
      // פענוח סלחני: הלוג נכתב בקידוד של ה-installer (ANSI או UTF-16), ובית
      // אחד לא-חוקי לא יבלע את ההסבר היחיד שיש לכישלון. ה-NUL-ים מוסרים כדי
      // ש-UTF-16 לא ייקרא כטקסט מנוקד באפסים.
      final text = utf8
          .decode(file.readAsBytesSync(), allowMalformed: true)
          .replaceAll(String.fromCharCode(0), '');
      final lines = text
          .split('\n')
          .map((line) => line.trimRight())
          .where((line) => line.isNotEmpty)
          .toList();
      if (lines.isEmpty) return null;
      final from = math.max(0, lines.length - _installLogTailLines);
      return lines.skip(from).join('\n');
    } catch (_) {
      return null;
    }
  }

  void _deleteQuietly(String path) {
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }

  // ------------------------------------------------------------------ macOS

  /// המסלול המשותף לכל התקנה ב-macOS: מכינים את ה-`.app` בתיקיית staging
  /// (דרך [stageApp] — חילוץ zip או העתקה מ-dmg), ואז מחליפים בו את
  /// ההתקנה הקיימת בתיקיית ההתקנה.
  ///
  /// **למה staging ולא חילוץ ישר לתיקיית ההתקנה:** אם החילוץ ייכשל באמצע
  /// (רשת/דיסק/הפסקת חשמל), ההתקנה הקיימת של המשתמש עדיין שלמה ותקינה —
  /// היא מוחלפת רק ברגע אחד, אחרי שה-`.app` החדשה כבר מוכנה במלואה.
  Future<String> _installMacApp({
    required String installDir,
    required Future<void> Function(String stagingDir) stageApp,
  }) async {
    final stagingDir = p.join(installDir, _macStagingDirName);
    final previousDir = p.join(installDir, _macPreviousDirName);

    await _deleteDirQuietly(stagingDir);
    await Directory(stagingDir).create(recursive: true);

    try {
      await stageApp(stagingDir);

      final stagedApp = await _appLocator.findIn(stagingDir);
      if (stagedApp == null) {
        throw OtzariaUserError(
          AppL10n.strings.appDomain.macAppNotFoundInArchive,
        );
      }

      // ה-app נכנס לתיקיית ההתקנה תחת אותו שם שיש לו בחבילה (למשל
      // "אוצריא.app"), כדי שנחליף בפועל התקנה קודמת ולא ניצור שנייה לידה.
      final appName = p.basename(stagedApp);
      final targetApp = p.join(installDir, appName);

      await _swapInApp(
        stagedApp: stagedApp,
        targetApp: targetApp,
        previousDir: previousDir,
      );

      // ה-app של אוצריא חתום ad-hoc (בלי Developer ID ובלי notarization).
      // אנחנו מורידים את הארכיון ישירות דרך dart:io ולכן macOS לא מסמן
      // אותו ב-quarantine, ו-Gatekeeper לא חוסם — אבל אם המשתמש הביא את
      // הארכיון בעצמו (דפדפן, AirDrop) הסימון כן יהיה שם ויחסום. הסרה
      // best-effort מכסה גם את המקרה הזה.
      await _stripQuarantineQuietly(targetApp);

      return targetApp;
    } finally {
      await _deleteDirQuietly(stagingDir);
    }
  }

  /// מחליף את [targetApp] ב-[stagedApp] דרך שתי פעולות `rename` באותו
  /// volume, עם שחזור אם השנייה נכשלה.
  Future<void> _swapInApp({
    required String stagedApp,
    required String targetApp,
    required String previousDir,
  }) async {
    final existing = Directory(targetApp);
    final hasExisting = await existing.exists();

    String? backupPath;
    if (hasExisting) {
      await _deleteDirQuietly(previousDir);
      await Directory(previousDir).create(recursive: true);
      backupPath = p.join(previousDir, p.basename(targetApp));
      await existing.rename(backupPath);
    }

    try {
      await Directory(stagedApp).rename(targetApp);
    } catch (e) {
      // ההכנסה נכשלה — מחזירים את ההתקנה הקודמת למקומה כדי לא להשאיר את
      // המשתמש בלי אוצריא בכלל.
      if (backupPath != null) {
        try {
          await Directory(backupPath).rename(targetApp);
        } catch (_) {}
      }
      throw OtzariaUserError(AppL10n.strings.appDomain.macReplaceFailed('$e'));
    }

    await _deleteDirQuietly(previousDir);
  }

  /// חילוץ עם `ditto` ולא עם unzip/package:archive — `ditto` הוא הכלי
  /// היחיד ב-macOS ששומר על symlinks, resource forks ו-extended attributes
  /// של ה-bundle כמו שהם. חילוץ "רגיל" שובר את החתימה הדיגיטלית של
  /// ה-`.app` (וגם את ה-frameworks שבתוכו), ואז macOS מסרב להריץ אותו.
  Future<void> _extractZipTo(String zipPath, String destinationDir) async {
    final result = await Process.run('/usr/bin/ditto', [
      '-x',
      '-k',
      zipPath,
      destinationDir,
    ]);
    if (result.exitCode != 0) {
      throw OtzariaUserError(
        AppL10n.strings.appDomain.dittoExtractFailed(
          result.exitCode,
          'stderr: ${result.stderr}',
        ),
      );
    }
  }

  /// מרכיב את ה-dmg על נקודת עגינה מפורשת בתוך [destinationDir] (כדי לא
  /// להיאלץ לפענח את פלט ה-plist של `hdiutil`), מעתיק ממנה את ה-`.app`
  /// ומנתק — גם אם ההעתקה נכשלה.
  Future<void> _copyAppFromDmg(String dmgPath, String destinationDir) async {
    final mountPoint = p.join(destinationDir, '.mnt');
    await Directory(mountPoint).create(recursive: true);

    final attach = await Process.run('/usr/bin/hdiutil', [
      'attach',
      dmgPath,
      '-nobrowse',
      '-readonly',
      '-noverify',
      '-mountpoint',
      mountPoint,
    ]);
    if (attach.exitCode != 0) {
      throw OtzariaUserError(
        AppL10n.strings.appDomain.hdiutilAttachFailed(
          attach.exitCode,
          'stderr: ${attach.stderr}',
        ),
      );
    }

    try {
      final appInDmg = await _appLocator.findIn(mountPoint);
      if (appInDmg == null) {
        throw OtzariaUserError(AppL10n.strings.appDomain.macAppNotFoundInDmg);
      }

      // גם כאן ditto ולא cp -R, מאותה סיבה שב-[_extractZipTo].
      final copy = await Process.run('/usr/bin/ditto', [
        appInDmg,
        p.join(destinationDir, p.basename(appInDmg)),
      ]);
      if (copy.exitCode != 0) {
        throw OtzariaUserError(
          AppL10n.strings.appDomain.dittoCopyFailed(
            copy.exitCode,
            'stderr: ${copy.stderr}',
          ),
        );
      }
    } finally {
      await Process.run('/usr/bin/hdiutil', ['detach', mountPoint, '-quiet']);
      await _deleteDirQuietly(mountPoint);
    }
  }

  Future<void> _stripQuarantineQuietly(String path) async {
    try {
      await Process.run('/usr/bin/xattr', [
        '-dr',
        'com.apple.quarantine',
        path,
      ]);
    } catch (_) {
      // best-effort בלבד.
    }
  }

  void _throwIfCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) throw const OtzariaDownloadCancelled();
  }

  Future<void> _deleteDirQuietly(String path) async {
    try {
      final dir = Directory(path);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  // ----------------------------------------------------------------- משותף

  Future<String> _waitForInstalledApp({
    required String installDir,
    required Duration timeout,
  }) async {
    final deadline = DateTime.now().add(timeout);

    while (DateTime.now().isBefore(deadline)) {
      final found = await _appLocator.findIn(installDir);
      if (found != null) return found;
      await Future<void>.delayed(const Duration(seconds: 2));
    }

    throw OtzariaInstallNotDetected(
      AppL10n.strings.appDomain.installNotDetected(
        installDir,
        timeout.inSeconds,
      ),
    );
  }

  Future<_ExeSnapshot?> _exeSnapshotIn(String? installDir) async {
    if (installDir == null) return null;
    final launchPath = await _appLocator.findIn(installDir);
    if (launchPath == null) return null;
    final stat = File(launchPath).statSync();
    if (stat.type == FileSystemEntityType.notFound) return null;
    return (
      path: launchPath,
      version: _readVersionQuietly(launchPath),
      size: stat.size,
      modified: stat.modified,
    );
  }

  bool _isUnchanged(String launchPath, String version, _ExeSnapshot before) {
    if (!p.equals(launchPath, before.path) || version != before.version) {
      return false;
    }
    final stat = File(launchPath).statSync();
    return stat.size == before.size && stat.modified == before.modified;
  }

  static bool _isOlderBase(String installed, String tagName) =>
      OtzariaUpdateCheckResult.compareBases(
        OtzariaUpdateCheckResult.versionFromDisk(installed),
        tagName,
        leftCarriesHotfix: OtzariaUpdateCheckResult.carriesVersionCode(
          installed,
        ),
      ) <
      0;

  String? _readVersionQuietly(String launchPath) {
    try {
      return _versionReader.readVersion(launchPath);
    } catch (_) {
      return null;
    }
  }

  void dispose() => _httpClient.close();
}
