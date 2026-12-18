/// קישורי העומק של אוצריא (`otzaria://...`) שהלאנצ'ר מפעיל.
///
/// אוצריא רושמת את הסכימה במערכת ההפעלה, אבל אנחנו לא נשענים על הרישום:
/// הקישור נמסר **לקובץ ההרצה שזוהה** כארגומנט — בדיוק מה שמטפל הפרוטוקול
/// היה עושה (`"otzaria.exe" "%1"`) — ולכן זה עובד גם בהתקנה ניידת, שאינה
/// רושמת את הסכימה בכלל. מופע שכבר פתוח מקבל את הקישור דרך ה-single-instance
/// של אוצריא ולא נפתח שוב.
abstract final class OtzariaDeepLinks {
  /// רענון הספרייה מהדיסק ועדכון אינדקס החיפוש — הקישור שאוצריא הוסיפה
  /// בשביל תוכנה חיצונית שמחליפה את `seforim.db`. אין לו פרמטרים: אוצריא
  /// מזהה לבד אילו ספרים השתנו (השוואת טביעות-אצבע ב-`ReconcileIndex`).
  static const String libraryReindex = 'otzaria://library/reindex';

  /// אוצריא מעדכנת את הספרייה בעצמה מתיקיית ה-`mirror` שבכונן. [requestId]
  /// חוזר בשורות התוצאה שלה (`library_update_results.jsonl`).
  static String libraryUpdateFromMirror({
    required String mirrorPath,
    required String requestId,
  }) =>
      'otzaria://library/update-from-mirror'
      '?path=${Uri.encodeComponent(mirrorPath)}&request=$requestId';
}
