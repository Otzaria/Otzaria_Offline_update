import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

/// מסכמה 8 צורת הדף יושבת במסד, ואוצריא כבר לא משתמשת בארכיון ה-PDF.
const int kFirstSchemaWithoutBavliPdf = 8;

/// האם המסד שב-[dbPath] בסכמה שאין לה צורך ב-PDF של הבבלי. כל אי-ודאות
/// (קובץ חסר, מטא-דאטה פגומה) נענית ב-`false`: עדיף להתקין מיותר מלהחסיר.
Future<bool> bavliPdfNotNeeded(String dbPath) async {
  if (!File(dbPath).existsSync()) return false;
  return Isolate.run(() {
    Database? db;
    try {
      // immutable: אין נעילה גם כשה-patch האחרון כותב לאותו קובץ.
      db = sqlite3.open(
        Uri.file(dbPath).replace(query: 'immutable=1').toString(),
        mode: OpenMode.readOnly,
        uri: true,
      );
      final rows = db.select(
        "SELECT value FROM schema_meta WHERE key = 'db_schema_version'",
      );
      if (rows.length != 1) return false;
      final version = int.tryParse(rows.single['value'].toString());
      return version != null && version >= kFirstSchemaWithoutBavliPdf;
    } catch (_) {
      return false;
    } finally {
      db?.close();
    }
  });
}
