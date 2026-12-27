import 'package:otzaria_manager/otzaria_manager.dart'
    show
        LibraryMirrorHandoff,
        LibraryMirrorUpdateReport,
        LibraryMirrorUpdateResult;

/// איך נגמר עדכון הספרייה שנמסר לאוצריא. [unconfirmed] — בלי שורה סופית:
/// לעולם לא הצלחה. אחרי [failed] הנוסח ב-`errorMessage`, ואחרי
/// [smartSearchNotInstalled] (אוצריא סיימה, והחיפוש החכם חסר) — ב-`applyNote`.
enum LibraryHandoffEnd {
  completed,
  completedUnverified,
  upToDate,
  smartSearchNotInstalled,
  declined,
  unconfirmed,
  failed,
}

/// What the library controller needs from Otzaria to hand it the DB update;
/// `OtzariaModuleController` implements it.
abstract interface class OtzariaLibraryHandoffPort {
  Future<bool> canUpdateLibraryFromMirror();

  /// Throws when Otzaria could not be launched with the request.
  Future<LibraryMirrorHandoff> requestLibraryUpdateFromMirror({
    Future<void> Function(LibraryMirrorHandoff handoff)? beforeLaunch,
  });

  Future<LibraryMirrorUpdateResult> watchLibraryUpdateFromMirror(
    LibraryMirrorHandoff handoff, {
    void Function(LibraryMirrorUpdateReport report)? onReport,
    bool Function()? isCancelled,
    bool whileRunning = false,
  });

  Future<LibraryMirrorUpdateReport?> lastLibraryUpdateReport(
    LibraryMirrorHandoff handoff,
  );

  Future<bool> isOtzariaRunningNow();
}
