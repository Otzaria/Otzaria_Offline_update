import 'package:otzaria_l10n/otzaria_l10n.dart';

import 'plugin_catalog.dart';

/// מה סנכרון אחד באמת עשה. הקטלוג לבדו לא ענה על זה: הוא נראה זהה בין
/// "הכול כבר היה מעודכן" לבין "ניסינו והכול נכשל".
class PluginSyncOutcome {
  const PluginSyncOutcome({
    required this.catalog,
    required this.fetched,
    required this.skipped,
    this.serviceInstallersFetched = 0,
    this.failed = const [],
    this.incompleteMedia = const [],
    this.pendingPlugins = const {},
    this.storageFailure,
    this.incompatible = const [],
    this.versionMismatches = const [],
    this.cancelled = false,
    this.filteredOut = const [],
  });

  final PluginCatalog catalog;

  /// כמה תוספים ירדו בפועל מהרשת. עבודה מקומית בלבד (חילוץ `manifestId`
  /// מקובץ שכבר במראה) אינה הורדה, ולכן אינה נספרת כאן.
  final int fetched;

  /// כמה לא נגעו ברשת — כבר מעודכנים במראה.
  final int skipped;

  final int serviceInstallersFetched;

  /// שמות התוספים שקובץ ההתקנה שלהם התבקש ולא ירד. המראה עדיין חסרה
  /// אותם, ולכן בדיקת הרשת הבאה תדווח עליהם שוב — וזה נכון.
  final List<String> failed;

  /// תוספים שאין להם אף בילד שירוץ על גרסת אוצריא שהכונן נושא, ולכן לא
  /// ירד להם קובץ. **לא כשל** ולא מוצג למשתמש — נכתב ליומן בלבד, כדי
  /// שיהיה אפשר לענות על "למה התוסף הזה לא בכונן".
  /// כל פריט הוא `שם התוסף (דורש X)`.
  final List<String> incompatible;

  /// בילדים שגרסת המניפסט שלהם שונה מזו שבאתר (מנהל שינה את המספר בלי קובץ
  /// חדש). נשמרים, ונכתבים ליומן בלבד.
  final List<String> versionMismatches;

  /// שמות תוספים שלא ירדו בגלל סינון ההורדה. ליומן בלבד, ואינו כשל.
  final List<String> filteredOut;

  /// העצירה נקלטה לפני סוף הסנכרון — מבנה החנות לא נמשך, והמראה חלקית.
  final bool cancelled;

  /// תוספים שהתמונה או צילומי המסך שלהם לא ירדו; אינו כשל התקנה.
  final List<String> incompleteMedia;

  /// תוספים עם קובץ, מדיה או מתקין שירות שחסרים, לפי מזהה הקטלוג.
  /// בכשל אחסון גם תוכן שלא הגיעו אליו עשוי להיות חסר.
  final Map<String, String> pendingPlugins;

  /// הכונן התמלא באמצע והמראה חלקית. [failed] אינו כולל תוספים שלא הגיעו אליהם.
  final StorageFullException? storageFailure;

  bool get hasFailures => failed.isNotEmpty;

  bool get hasStorageFailure => storageFailure != null;

  /// הסנכרון אינו מוכיח שהמראה שלמה: מדיה, אחסון, כשל או ביטול.
  bool get provesMissingContent => hasIncompleteSync || cancelled;

  bool get hasIncompleteSync =>
      hasFailures || incompleteMedia.isNotEmpty || hasStorageFailure;
}
