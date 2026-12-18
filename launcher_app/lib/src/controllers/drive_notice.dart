// מה להגיד על הכונן בזמן שאוצריא מעדכנת את הספרייה: פונקציה טהורה, בלי
// Flutter, כדי שכל מצב ייבדק בטבלה.

enum DriveNotice {
  /// אוצריא (או הכלי) עוד קוראת מהכונן.
  keep,

  /// אוצריא סיימה לקרוא, אבל הכלי עוד קורא ממנו באותה הרצה.
  keepUntilToolFinishes,

  /// שום דבר כבר לא קורא מהכונן.
  disconnectNow,
}

/// [sourceReleased] — השורה האחרונה של אוצריא היא `source_released`.
/// [laterWorkReadsDrive] — שלב של הכלי, אחרי הספרייה, עוד יקרא מהכונן באותה
/// הרצה (התוכנה והתוספים מגיעים משם; נלווים וחיפוש חכם מחכים להרצה הבאה).
DriveNotice deriveDriveNotice({
  required bool sourceReleased,
  required bool laterWorkReadsDrive,
}) {
  if (!sourceReleased) return DriveNotice.keep;
  return laterWorkReadsDrive
      ? DriveNotice.keepUntilToolFinishes
      : DriveNotice.disconnectNow;
}
