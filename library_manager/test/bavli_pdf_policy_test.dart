import 'dart:io';

import 'package:library_manager/src/services/bavli_pdf_policy.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bavli-policy-test-');
    dbPath = p.join(tempDir.path, 'seforim.db');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  void buildDb(String? version) {
    final db = sqlite3.open(dbPath);
    db.execute('CREATE TABLE schema_meta(key TEXT PRIMARY KEY, value TEXT)');
    if (version != null) {
      db.execute(
        "INSERT INTO schema_meta(key, value) VALUES('db_schema_version', ?)",
        [version],
      );
    }
    db.close();
  }

  test('סכמה 8 — אין צורך ב-PDF', () async {
    buildDb('8');
    expect(await bavliPdfNotNeeded(dbPath), isTrue);
  });

  test('סכמה 7 — עדיין צריך', () async {
    buildDb('7');
    expect(await bavliPdfNotNeeded(dbPath), isFalse);
  });

  test('אין שורת גרסה — עדיף להתקין', () async {
    buildDb(null);
    expect(await bavliPdfNotNeeded(dbPath), isFalse);
  });

  test('קובץ שאינו SQLite או ריק — עדיף להתקין', () async {
    File(dbPath).writeAsStringSync('not a database');
    expect(await bavliPdfNotNeeded(dbPath), isFalse);
    File(dbPath).writeAsBytesSync(const []);
    expect(await bavliPdfNotNeeded(dbPath), isFalse);
  });

  test('נתיב עם רווחים ועברית נקרא כראוי', () async {
    final dir = Directory(p.join(tempDir.path, 'ספרייה חדשה'))..createSync();
    dbPath = p.join(dir.path, 'seforim.db');
    buildDb('8');
    expect(await bavliPdfNotNeeded(dbPath), isTrue);
  });

  test('סכמה גבוהה מ-8 — אין צורך', () async {
    buildDb('9');
    expect(await bavliPdfNotNeeded(dbPath), isTrue);
  });

  test('ערך לא מספרי — עדיף להתקין', () async {
    buildDb('abc');
    expect(await bavliPdfNotNeeded(dbPath), isFalse);
  });

  test('נתיב עם # ו-% בשם נקרא כראוי', () async {
    dbPath = p.join(tempDir.path, 'a#b%c', 'seforim.db');
    Directory(p.dirname(dbPath)).createSync();
    buildDb('8');
    expect(await bavliPdfNotNeeded(dbPath), isTrue);
  });

  test('הקריאה אינה נחסמת כשחיבור אחר מחזיק נעילת כתיבה', () async {
    buildDb('8');
    final writer = sqlite3.open(dbPath)..execute('BEGIN EXCLUSIVE');
    try {
      expect(await bavliPdfNotNeeded(dbPath), isTrue);
    } finally {
      writer.execute('ROLLBACK');
      writer.close();
    }
  });

  test('קובץ שאינו קיים', () async {
    expect(await bavliPdfNotNeeded(p.join(tempDir.path, 'none.db')), isFalse);
  });
}
