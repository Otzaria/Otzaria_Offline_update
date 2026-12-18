import 'package:seforim_library_updater/seforim_library_updater.dart';

import '../services/companion_assets.dart';
import '../services/semantic_search_assets.dart'
    show
        SemanticEngineIncompatibleException,
        SmartSearchState,
        SmartSearchStatus;

/// תוצאת בדיקת עדכון למסד (ה-DB).
///
/// [dbPath] כבר לא יכול להיות null בזרימה הרגילה: אם לא נמצא DB קיים (לא
/// בנתיב מותאם אישית ולא בברירת המחדל של אוצריא), [LibraryManager]
/// מצביע אוטומטית על נתיב ברירת מחדל משלו וממשיך לתוכנית הורדה מלאה —
/// בדיוק כמו שהתקנה ראשונה של אוצריא עצמה עובדת. [isFreshInstall] מציין
/// את המצב הזה כדי שה-UI יוכל להציג הודעה מתאימה ("מוריד בפעם הראשונה"
/// לעומת "מעדכן"). המשתמש עדיין יכול להצביע ידנית על קובץ DB קיים משלו
/// דרך `LibraryManager.setCustomDbPath`, אבל זו כבר לא חובה.
class LibraryUpdateCheckResult {
  const LibraryUpdateCheckResult({
    required this.dbPath,
    this.localVersion,
    this.plan,
    this.isFreshInstall = false,
    this.latestVersion,
    this.latestContentTag,
    this.pendingCompanions = const {},
    this.unavailableCompanions = const {},
    this.mirroredCompanions = const {},
    this.semanticPending = false,
    this.semanticConsentGranted = false,
    this.semanticByOtzaria = false,
    this.semanticStatus,
    this.semanticIncompatibility,
    this.mirrorDownloadIncomplete = false,
    this.personalMirrorNeedsDownload = false,
    this.readableDbSchemaVersion,
    this.needsNewerOtzaria = false,
  });

  final String? dbPath;
  final LocalDbVersion? localVersion;
  final LibraryUpdatePlan? plan;
  final bool isFreshInstall;

  /// הקבצים הנלווים (תלמוד/קטלוג/מילון) שבמראה יש מהם חדש ממה שמותקן.
  /// אוצריא מרעננת אותם בכל עדכון ספרייה, ולכן גם מסד מעודכן יכול להשאיר
  /// עבודה — ראו `CompanionAssetsInstaller`.
  ///
  /// **קבוצה ולא `bool`:** הצעה שאינה יודעת לומר על מה היא מדברת מוצגת
  /// כ"יש עדכון לספרייה" ליד "גרסה 27 → 27", ונקראת כתקלה.
  final Set<CompanionAsset> pendingCompanions;

  /// פריטים שרשומים במניפסט של המראה אבל הקובץ שלהם חסר או קטוע שם. **אינם
  /// הצעה** — אי אפשר להשלים אותם כאן — אבל כן מגיעים ללוג, כי הם אומרים
  /// שהמראה שעל הכונן חלקית.
  final Set<CompanionAsset> unavailableCompanions;

  /// מה שרשום במניפסט של המראה בכלל. ריק = הכונן לא נשא אף קובץ נלווה, ובלי
  /// ההבחנה הזו "אין מה להתקין" ו"לא הובא דבר" נראו זהים בלוג (issue #33).
  final Set<CompanionAsset> mirroredCompanions;

  final bool semanticPending;
  final bool semanticConsentGranted;

  /// Otzaria declares `semanticFromMirror` and would take this update after
  /// a hand-off; a first install is never its.
  final bool semanticByOtzaria;

  /// What the smart-search check found, state by state; `null` = it did not
  /// run. Only [SmartSearchStatus.allClear] means nothing is left to do:
  /// [semanticPending] being false never does.
  final SmartSearchStatus? semanticStatus;

  SmartSearchState get semanticState =>
      semanticStatus?.state ?? SmartSearchState.unverified;

  bool get semanticAllClear => semanticStatus?.allClear ?? false;

  /// Why the drive's smart-search vectors cannot install here; they are not
  /// offered while it is set.
  final SemanticEngineIncompatibleException? semanticIncompatibility;
  final bool mirrorDownloadIncomplete;

  /// The mirror cannot update the lowest registered version to its newest
  /// readable content, even if this computer is already up to date.
  final bool personalMirrorNeedsDownload;
  final int? readableDbSchemaVersion;
  final bool needsNewerOtzaria;

  bool get companionsPending =>
      pendingCompanions.isNotEmpty ||
      (semanticPending && semanticConsentGranted);

  /// הגרסה הגבוהה ביותר שיש במראה — מה שהמסד אמור להגיע אליו.
  final int? latestVersion;

  /// ה-tag של ה-release **החדש ביותר** שבמראה, זה שהתוכן העדכני מגיע ממנו.
  /// נרשם אחרי החלה שהגיעה ל-[latestVersion] כ"התוכן שמותקן אצלנו", וכך
  /// מזוהה בהמשך מסד שפורסם מחדש באותו `db_version`. **לא** ה-tag של נושא
  /// המסד המלא — הוא יושב ב-`LibraryUpdatePlan.fullDbReleaseTag`.
  final String? latestContentTag;

  /// נשמר לצורך תאימות לאחור בלבד — כמעט ולא אמור להיות true יותר, כי
  /// [LibraryManager.checkForUpdate] תמיד מצביע על נתיב (קיים או ברירת
  /// מחדל חדשה) מעכשיו.
  bool get needsManualDbPath => dbPath == null;

  /// יש עבודה על המסד עצמו (דלתא או הורדה מלאה).
  bool get dbUpdateAvailable =>
      plan != null && plan!.kind != LibraryUpdatePlanKind.none;

  /// `true` כשמסלול הדלתא נכשל וניתן לנסות במקומו את המסד המלא שבמראה —
  /// ראו [LibraryManager.applyUpdate] ו-[LibraryUpdatePlan.fullDownloadFallback].
  bool get canFallBackToFullDownload => plan?.fullDownloadFallback != null;

  bool get updateAvailable => dbUpdateAvailable || companionsPending;
}
