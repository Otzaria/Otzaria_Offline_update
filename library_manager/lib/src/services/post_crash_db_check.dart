import 'dart:isolate';

import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

/// פתיחה לכתיבה מגלגלת hot journal שנשאר מקטיעה; קריאת הסכמה מוכיחה שהמסד
/// נפתח. בכוונה בלי `quick_check`: סריקה של ~7GB בכונן נייד לוקחת דקות.
Future<bool> openableAfterCrash(String dbPath) =>
    Isolate.run(() => _openableAfterCrash(dbPath));

bool _openableAfterCrash(String dbPath) {
  sqlite3.Database? db;
  try {
    db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readWrite);
    db.execute('PRAGMA busy_timeout = 5000');
    return db.select('SELECT count(*) FROM sqlite_master').isNotEmpty;
  } on sqlite3.SqliteException catch (e) {
    if (LocalDbVersionReader.isPermanentlyUnreadable(e.extendedResultCode)) {
      return false;
    }
    final reason = switch (LocalDbVersionReader.unreadableReasonFor(
      e.extendedResultCode,
      opened: db != null,
    )) {
      LocalDbUnreadableReason.interruptedWrite =>
        LocalDbUnreadableReason.readOnlyLocation,
      final other => other,
    };
    if (reason != null) {
      throw LocalDbUnreadableException(reason, e.extendedResultCode, e.message);
    }
    rethrow;
  } finally {
    db?.close();
  }
}
