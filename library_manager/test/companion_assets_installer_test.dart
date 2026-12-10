import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/zstd_file_decompressor.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show PatchDownloader;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'support/zstd_fixtures.dart';

/// הפער שנסגר כאן: אוצריא מרעננת בכל עדכון ספרייה שלושה קבצים נלווים
/// **מהרשת**. במחשב הלא-מקוון אין רשת, ולכן הם נוסעים במראה ומותקנים כאן —
/// לאותם יעדים ועם אותם סימוני-גרסה שאוצריא בודקת.
void main() {
  final bindings = nativeZstd();

  late Directory tempDir;
  late String mirrorDir;
  late String libraryDir;
  late String dbPath;
  const installer = CompanionAssetsInstaller();

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('companions-test-');
    mirrorDir = p.join(tempDir.path, 'mirror', 'companions');
    libraryDir = p.join(tempDir.path, 'books');
    dbPath = p.join(libraryDir, 'seforim.db');
    await Directory(mirrorDir).create(recursive: true);
    await Directory(libraryDir).create(recursive: true);
    await File(dbPath).writeAsString('db');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  /// אורכו האמיתי של קובץ במראה. הרשומה מצהירה עליו, ו-`pendingWork` פוסלת
  /// רשומה שאינה תואמת — בדיוק כמו שכתיבת המראה מבטיחה.
  int mirrorSize(String fileName) =>
      File(p.join(mirrorDir, fileName)).lengthSync();

  String mirrorSha256(String fileName) => sha256
      .convert(File(p.join(mirrorDir, fileName)).readAsBytesSync())
      .toString();

  /// הפריטים שהבדיקה תציע. [delivered] הוא מה שהתקנה קודמת כבר מסרה כאן.
  Future<Set<CompanionAsset>> pending([
    Map<CompanionAsset, String> delivered = const {},
  ]) async => (await installer.pendingWork(
    mirrorDir: mirrorDir,
    dbPath: dbPath,
    delivered: delivered,
  )).pending;

  Future<void> writeManifest(Map<String, dynamic> entries) async {
    await File(
      p.join(mirrorDir, CompanionMirrorManifest.fileName),
    ).writeAsString(
      jsonEncode({
        'formatVersion': 1,
        'exportedAt': '2026-08-09T00:00:00.000Z',
        ...entries,
      }),
    );
  }

  test('אין מראה — דיווח ריק ואין עבודה ממתינה', () async {
    final report = await installer.install(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(report.outcomes, isEmpty);
    expect(await pending(), isEmpty);
  });

  group('מילון החיפוש', () {
    test(
      'digest חדש באותו תג מותקן ונרשם גם בסימון וגם ברשומת המסירה',
      () async {
        const digest =
            'e2f31a1891597072286637d1978390dd35f8a6ca1f3dfe07fb232baccb07d1d2';
        await writeManifest({
          'dictionary': {
            'fileName': 'lexical.db',
            'size': 7,
            'tag': 'v2',
            'sha256': digest,
          },
        });
        await File(p.join(libraryDir, 'lexical.db')).writeAsString('OLD');
        final marker = File(p.join(libraryDir, 'lexical.db.version'));
        await marker.writeAsString('old-digest');
        const delivered = {CompanionAsset.dictionary: 'v2'};
        expect(await pending(delivered), {CompanionAsset.dictionary});
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
          delivered: delivered,
        );
        expect(
          report.outcomes[CompanionAsset.dictionary],
          CompanionInstallOutcome.installed,
        );
        expect(await marker.readAsString(), digest);
        expect(report.delivered[CompanionAsset.dictionary], digest);
        expect(await pending(report.delivered), isEmpty);
      },
    );

    test('פרסום מחדש בתג אחר ובאותו digest אינו מוצע שוב', () async {
      const digest =
          'e2f31a1891597072286637d1978390dd35f8a6ca1f3dfe07fb232baccb07d1d2';
      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v2',
          'sha256': digest,
        },
      });
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(report.delivered[CompanionAsset.dictionary], digest);

      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v3',
          'sha256': digest,
        },
      });
      await File(p.join(libraryDir, 'lexical.db')).writeAsString('NEWER');
      await File(
        p.join(libraryDir, 'lexical.db.version'),
      ).writeAsString('otzaria-digest');

      expect(await pending(), {CompanionAsset.dictionary});
      expect(await pending(report.delivered), isEmpty);
      expect(
        await pending(const {CompanionAsset.dictionary: 'v2|$digest'}),
        isEmpty,
      );
    });

    test('מילון שאוצריא השאירה ממתין (.next) נמחק בהתקנה', () async {
      final target = File(p.join(libraryDir, 'lexical.db'));
      final staged = File('${target.path}.next');
      final stagedMarker = File('${staged.path}.version');
      await staged.writeAsString('STALE');
      await stagedMarker.writeAsString('v1');

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
      expect(await target.readAsString(), 'LEXICAL');
      expect(staged.existsSync(), isFalse);
      expect(stagedMarker.existsSync(), isFalse);
    });

    test('ממתין של אוצריא שאי אפשר למחוק מכשיל את ההתקנה', () async {
      final target = File(p.join(libraryDir, 'lexical.db'));
      await target.writeAsString('OLD');
      await Directory('${target.path}.next.version').create();

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(await target.readAsString(), 'OLD');
    });

    test('סימון תג ישן אינו מסתיר מילון חדש באותו תג עם digest', () async {
      const digest =
          'e2f31a1891597072286637d1978390dd35f8a6ca1f3dfe07fb232baccb07d1d2';
      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v2',
          'sha256': digest,
        },
      });
      final target = File(p.join(libraryDir, 'lexical.db'));
      await target.writeAsString('OLD');
      final marker = File('${target.path}.version');
      await marker.writeAsString('v2');
      const delivered = {CompanionAsset.dictionary: 'v2'};
      expect(await pending(delivered), {CompanionAsset.dictionary});
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        delivered: delivered,
      );
      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
      expect(await target.readAsString(), 'LEXICAL');
      expect(await marker.readAsString(), digest);
      expect(await pending(report.delivered), isEmpty);
    });

    test('מילון שאוצריא סימנה ב-digest אינו מוצע או מוחלף שוב', () async {
      const digest =
          '554085db9c68f7b44855d0dad42b3a5e41b836d3b0d2ec3b5a5aeea84416a4fb';
      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v0.3.1',
          'sha256': digest,
        },
      });
      await File(p.join(libraryDir, 'lexical.db')).writeAsString('CURRENT');
      await File(
        p.join(libraryDir, 'lexical.db.version'),
      ).writeAsString(digest);
      expect(await pending(), isEmpty);
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.alreadyUpToDate,
      );
    });

    setUp(() async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
      });
    });

    test('מותקן לצד המסד עם סימון גרסה, ובריצה שנייה כבר מעודכן', () async {
      expect(await pending(), {CompanionAsset.dictionary});

      final first = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        first.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
      expect(
        File(p.join(libraryDir, 'lexical.db')).readAsStringSync(),
        'LEXICAL',
      );
      // הסימון שאוצריא קוראת (`<dest>.version`).
      expect(
        File(p.join(libraryDir, 'lexical.db.version')).readAsStringSync(),
        'v2',
      );

      final second = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        second.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.alreadyUpToDate,
      );
      expect(await pending(), isEmpty);
      // מה שנרשם כ"נמסר כאן" — הראיה שמונעת הצעה חוזרת בהמשך.
      expect(second.delivered[CompanionAsset.dictionary], 'v2');
    });

    test('כל תת-שלב של ההתקנה נרשם בלוג עם משך', () async {
      final lines = <String>[];
      installTimingSink = (stage, _) => lines.add(stage);
      addTearDown(() => installTimingSink = null);
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      expect(lines, containsAll(['dictionary.copyHash', 'dictionary.swap']));
    });

    test('תג שונה במראה מחליף את הקובץ המותקן', () async {
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('NEWER');
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 5, 'tag': 'v3'},
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
      expect(
        File(p.join(libraryDir, 'lexical.db')).readAsStringSync(),
        'NEWER',
      );
    });

    /// הלולאה השקטה: נכס קטוע (הורדה שנקטעה והשאירה 0 בתים) הותקן, סומן,
    /// ודווח `installed` — בעוד הפרדיקט של אוצריא פוסל אותו לנצח. התוצאה
    /// הייתה "יש עדכון לספרייה" בכל פתיחה, בלי שגיאה ובלי שורה בלוג.
    test('מילון ריק במראה מדווח ככשל, לא כהתקנה שהצליחה', () async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsBytes(const []);
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 0, 'tag': 'v9'},
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.failed,
      );
      expect(report.errors[CompanionAsset.dictionary], isNotNull);
      expect(report.delivered, isEmpty);
      // הקובץ שבמראה עצמו קטוע, ולכן זו אינה הצעה שאפשר להשלים כאן: היא
      // מדווחת כ"חסר במראה" ואינה חוזרת כ"יש עדכון" בכל פתיחה.
      final report2 = await installer.pendingWork(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(report2.pending, isEmpty);
      expect(report2.unavailable, {CompanionAsset.dictionary});
    });
  });

  group('קטלוג otzar-HB', () {
    /// מסד קטלוג אמיתי — האימות קורא ממנו `db_meta.version`, בדיוק כמו
    /// `ExternalCatalogRepository.getCurrentDatabaseVersion`.
    void writeCatalogDb(String path, {int? version}) {
      final db = sqlite3.sqlite3.open(path);
      db.execute(
        'CREATE TABLE IF NOT EXISTS db_meta '
        '(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      if (version != null) {
        db.execute(
          'INSERT OR REPLACE INTO db_meta (key, value) VALUES (?, ?)',
          ['version', '$version'],
        );
      }
      db.close();
    }

    test('מותקן והגרסה מוחתמת ב-db_meta', () async {
      writeCatalogDb(p.join(mirrorDir, 'otzar-HB_catalog.db'));
      await writeManifest({
        'catalog': {
          'fileName': 'otzar-HB_catalog.db',
          'size': mirrorSize('otzar-HB_catalog.db'),
          'version': 42,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.catalog],
        CompanionInstallOutcome.installed,
      );

      final installed = p.join(libraryDir, 'otzar-HB_catalog.db');
      final db = sqlite3.sqlite3.open(
        installed,
        mode: sqlite3.OpenMode.readOnly,
      );
      final rows = db.select("SELECT value FROM db_meta WHERE key = 'version'");
      db.close();
      expect(rows.first.values.first, '42');
    });

    test('גרסה מותקנת חדשה או שווה — לא נוגעים בקובץ', () async {
      writeCatalogDb(p.join(mirrorDir, 'otzar-HB_catalog.db'));
      writeCatalogDb(p.join(libraryDir, 'otzar-HB_catalog.db'), version: 42);
      await writeManifest({
        'catalog': {
          'fileName': 'otzar-HB_catalog.db',
          'size': 1,
          'version': 42,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.catalog],
        CompanionInstallOutcome.alreadyUpToDate,
      );
    });
    test('קטלוג דחוס שאינו תואם את ה-sha256 אינו מחליף את המותקן', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final plain = p.join(tempDir.path, 'catalog-source.db');
      writeCatalogDb(plain);
      File(p.join(mirrorDir, 'otzar-HB_catalog.db.zst')).writeAsBytesSync(
        compressWithZstd(bindings, File(plain).readAsBytesSync()),
      );
      final installed = p.join(libraryDir, 'otzar-HB_catalog.db');
      writeCatalogDb(installed, version: 41);
      final before = File(installed).readAsBytesSync();
      await writeManifest({
        'catalog': {
          'fileName': 'otzar-HB_catalog.db.zst',
          'size': mirrorSize('otzar-HB_catalog.db.zst'),
          'version': 42,
          'sha256':
              'e3cc57e193d6512e6debf0e925febe757e87e85d66150a2f212aa8641940b027',
          'compressed': true,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.catalog],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(File(installed).readAsBytesSync(), before);
      expect(File('$installed.new').existsSync(), isFalse);
    });
  });

  group('תלמוד בבלי', () {
    /// ארכיון `tar.zst` אמיתי שמכיל את התיקייה `תלמוד בבלי/` — בדיוק המבנה
    /// שאוצריא מחלצת אל תיקיית האב.
    void writeTalmudArchive(String path, List<String> fileNames) {
      final archive = Archive();
      for (final name in fileNames) {
        final bytes = utf8.encode('pdf:$name');
        archive.add(ArchiveFile.bytes('תלמוד בבלי/$name', bytes));
      }
      final tar = TarEncoder().encodeBytes(archive);
      File(
        path,
      ).writeAsBytesSync(compressWithZstd(bindings!, Uint8List.fromList(tar)));
    }

    group('סכמה 8 — בלי ארכיון ה-PDF', () {
      void setSchema(String version) {
        File(dbPath).deleteSync();
        final db = sqlite3.sqlite3.open(dbPath);
        db.execute(
          'CREATE TABLE schema_meta(key TEXT PRIMARY KEY, value TEXT)',
        );
        db.execute(
          "INSERT INTO schema_meta(key, value) VALUES('db_schema_version', ?)",
          [version],
        );
        db.close();
      }

      Future<void> mirrorTalmud() async {
        writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
          'ברכות.pdf',
        ]);
        await writeManifest({
          'talmud': {
            'fileName': 'talmud_bavli_latest.tar.zst',
            'size': mirrorSize('talmud_bavli_latest.tar.zst'),
            'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
          },
        });
      }

      test('סכמה 8: לא ממתין ולא מותקן', () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        setSchema('8');
        await mirrorTalmud();
        expect(await pending(), isNot(contains(CompanionAsset.talmud)));
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(
          report.outcomes[CompanionAsset.talmud],
          CompanionInstallOutcome.alreadyUpToDate,
        );
        expect(
          Directory(p.join(libraryDir, 'תלמוד בבלי')).existsSync(),
          isFalse,
        );
      });

      test('סכמה 7: ההתנהגות הקודמת נשמרת', () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        setSchema('7');
        await mirrorTalmud();
        expect(await pending(), contains(CompanionAsset.talmud));
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(
          report.outcomes[CompanionAsset.talmud],
          CompanionInstallOutcome.installed,
        );
        expect(
          File(p.join(libraryDir, 'תלמוד בבלי', 'ברכות.pdf')).existsSync(),
          isTrue,
        );
      });
    });

    test('תת-שלבי התלמוד נרשמים בלוג עם משך', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v1',
          'compressed': true,
        },
      });
      final lines = <String>[];
      installTimingSink = (stage, _) => lines.add(stage);
      addTearDown(() => installTimingSink = null);
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      for (final stage in ['zstd', 'readTar', 'copy', 'swap']) {
        expect(lines.where((l) => l == 'talmud.$stage'), hasLength(1));
      }
    });

    test('ארכיון פגום בכונן מדווח כקובץ פגום שיש להוריד שוב (#368)', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      const name = 'talmud_bavli_latest.tar.zst';
      File(p.join(mirrorDir, name)).writeAsBytesSync([
        0x28, 0xB5, 0x2F, 0xFD, //
        ...List<int>.generate(4096, (i) => (i * 37 + 11) & 0xFF),
      ]);
      final sidecar = File(
        PatchDownloader.resumeSidecarPath(p.join(mirrorDir, name)),
      )..writeAsStringSync('{}');
      await writeManifest({
        'talmud': {
          'fileName': name,
          'size': mirrorSize(name),
          'tag': 'v1',
          'compressed': true,
        },
      });
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.failed,
      );
      final error = report.errors[CompanionAsset.talmud];
      expect(error, isA<FormatException>());
      expect(
        (error as FormatException).message,
        AppL10n.strings.libraryDomain.localFileHashMismatch(
          p.join(mirrorDir, name),
        ),
      );
      expect(sidecar.existsSync(), isFalse);
      expect(File(p.join(mirrorDir, name)).existsSync(), isFalse);
    });

    test(
      'קטלוג דחוס פגום בכונן מדווח כקובץ פגום שיש להוריד שוב (#368)',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        const name = 'otzar-HB_catalog.db.zst';
        File(p.join(mirrorDir, name)).writeAsBytesSync([
          0x28, 0xB5, 0x2F, 0xFD, //
          ...List<int>.generate(4096, (i) => (i * 37 + 11) & 0xFF),
        ]);
        await writeManifest({
          'catalog': {
            'fileName': name,
            'size': mirrorSize(name),
            'version': 42,
            'compressed': true,
          },
        });
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(
          report.outcomes[CompanionAsset.catalog],
          CompanionInstallOutcome.failed,
        );
        expect(
          (report.errors[CompanionAsset.catalog]! as FormatException).message,
          AppL10n.strings.libraryDomain.localFileHashMismatch(
            p.join(mirrorDir, name),
          ),
        );
        expect(File(p.join(mirrorDir, name)).existsSync(), isFalse);
      },
    );

    test('לפני ההחלפה כל הקבצים כבר מלאים בתיקיית הביניים', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final names = [for (var i = 0; i < 25; i++) 'מסכת$i.pdf'];
      writeTalmudArchive(
        p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'),
        names,
      );
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v1',
          'compressed': true,
        },
      });
      final staged = p.join(
        libraryDir,
        'תלמוד בבלי.offline-staging',
        'תלמוד בבלי',
      );
      var checked = 0;
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        beforeCommit: () async {
          if (!Directory(staged).existsSync()) return;
          for (final name in names) {
            expect(
              File(p.join(staged, name)).lengthSync(),
              utf8.encode('pdf:$name').length,
            );
            checked++;
          }
        },
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      expect(checked, greaterThanOrEqualTo(names.length));
    });

    test('קובץ ישן שנבדל מהארכיון באותיות בלבד אינו נכתב במקביל', () async {
      if (bindings == null || Platform.isLinux) {
        markTestSkipped('נדרשים zstd ומערכת קבצים שאינה רגישה לאותיות');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'sub/foo.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v1',
          'compressed': true,
        },
      });
      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      Directory(p.join(talmudDir, 'sub')).createSync(recursive: true);
      File(p.join(talmudDir, 'sub', 'Foo.pdf')).writeAsStringSync('OLD' * 100);
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      expect(
        File(p.join(talmudDir, 'sub', 'foo.pdf')).readAsStringSync(),
        'pdf:sub/foo.pdf',
      );
    });

    test('קובץ ישן בתת-תיקייה שהארכיון כותב מחדש אינו מועתק פעמיים', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'sub/a.pdf',
        'top.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v1',
          'compressed': true,
        },
      });
      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      Directory(p.join(talmudDir, 'sub')).createSync(recursive: true);
      File(p.join(talmudDir, 'sub', 'a.pdf')).writeAsStringSync('OLD' * 100);
      File(p.join(talmudDir, 'sub', 'keep.pdf')).writeAsStringSync('KEEP');
      int? total;
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        onProgress: (_, _, bytesTotal) => total ??= bytesTotal,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      expect(
        File(p.join(talmudDir, 'sub', 'a.pdf')).readAsStringSync(),
        'pdf:sub/a.pdf',
      );
      expect(
        File(p.join(talmudDir, 'sub', 'keep.pdf')).readAsStringSync(),
        'KEEP',
      );
      expect(
        File(p.join(talmudDir, 'top.pdf')).readAsStringSync(),
        'pdf:top.pdf',
      );
      expect(total, 'pdf:sub/a.pdf'.length + 'pdf:top.pdf'.length + 4);
    });

    test('מחולץ לתיקיית הספרייה, עם סימון הגרסה בסוף', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
        'שבת.pdf',
      ]);
      final digest = mirrorSha256('talmud_bavli_latest.tar.zst');
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v1',
          'sha256': digest,
          'compressed': true,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );

      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      expect(File(p.join(talmudDir, 'ברכות.pdf')).existsSync(), isTrue);
      expect(File(p.join(talmudDir, 'שבת.pdf')).existsSync(), isTrue);
      // הסימון נכתב עם ה-digest, כמו ב-`CompanionAssetsService`.
      expect(File(p.join(talmudDir, '.version')).readAsStringSync(), digest);
      // אין שאריות של ה-tar הזמני.
      expect(
        Directory(
          libraryDir,
        ).listSync().whereType<File>().map((f) => p.basename(f.path)),
        isNot(contains('talmud_bavli_latest.tar.zst.tar')),
      );

      final second = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        second.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.alreadyUpToDate,
      );
    });
    test(
      'אין מקום לתלמוד: StorageFullException, והפריטים הבאים לא מתחילים',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
          'ברכות.pdf',
        ]);
        await writeManifest({
          'talmud': {
            'fileName': 'talmud_bavli_latest.tar.zst',
            'size': mirrorSize('talmud_bavli_latest.tar.zst'),
            'tag': 'v1',
            'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
            'compressed': true,
          },
          'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
        });
        await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
        final warned = <Object>[];

        final report = await CompanionAssetsInstaller(freeBytesFor: (_) => 0)
            .install(
              mirrorDir: mirrorDir,
              dbPath: dbPath,
              onWarning: (_, error) => warned.add(error),
            );

        final failure = report.storageFailure!;
        expect(failure.dir, libraryDir);
        expect(failure.neededBytes, greaterThan(0));
        expect(failure.freeBytes, 0);
        expect(warned, [same(failure)]);
        expect(
          report.outcomes[CompanionAsset.talmud],
          CompanionInstallOutcome.failed,
        );
        expect(report.outcomes.containsKey(CompanionAsset.dictionary), isFalse);
        expect(File(p.join(libraryDir, 'lexical.db')).existsSync(), isFalse);
      },
    );

    test('מפרט התוכן נמדד מהארכיון ולא ממה שכבר ישב בתיקייה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
        'שבת.pdf',
      ]);
      final digest = mirrorSha256('talmud_bavli_latest.tar.zst');
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': digest,
          'compressed': true,
        },
      });
      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      final leftover = File(p.join(talmudDir, 'ישן', 'שריד.pdf'));
      await leftover.create(recursive: true);
      await leftover.writeAsBytes(Uint8List(4096));

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      final contents = jsonDecode(
        File(p.join(talmudDir, '.version.contents')).readAsStringSync(),
      );
      expect(contents['files'], 2);
      expect(
        contents['bytes'],
        utf8.encode('pdf:ברכות.pdf').length + utf8.encode('pdf:שבת.pdf').length,
      );

      leftover.deleteSync();
      expect(await pending({CompanionAsset.talmud: digest}), isEmpty);
    });

    test('סימון "installing" שנשאר מהתקנה שנקטעה מפעיל התקנה מחדש', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
          'compressed': true,
        },
      });
      final talmudDir = Directory(p.join(libraryDir, 'תלמוד בבלי'));
      await talmudDir.create(recursive: true);
      await File(
        p.join(talmudDir.path, '.version'),
      ).writeAsString('installing');

      expect(await pending(), {CompanionAsset.talmud});
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
    });

    /// רשומה בלי digest ובלי תג אינה נושאת מידע גרסה. ההתקנה כתבה עבורה סימון
    /// ריק והפרדיקט פסל אותו — כלומר חילוץ של ~450MB בכל פתיחה, לנצח.
    test('רשומה בלי digest ובלי תג — הריצה השנייה כבר מעודכנת', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'compressed': true,
        },
      });

      final first = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        first.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      final second = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        second.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.alreadyUpToDate,
      );
      expect(await pending(), isEmpty);
    });

    /// המחיקה קדמה לחילוץ, ולכן ארכיון קטוע השאיר את המשתמש בלי התלמוד שכבר
    /// היה לו — ועם סימון 'installing' שמזמין את אותו כשל בכל פתיחה.
    test('ארכיון פגום אינו מוחק את התלמוד שכבר מותקן', () async {
      final talmudDir = Directory(p.join(libraryDir, 'תלמוד בבלי'));
      await talmudDir.create(recursive: true);
      await File(p.join(talmudDir.path, 'ברכות.pdf')).writeAsString('ישן');
      await File(p.join(talmudDir.path, '.version')).writeAsString('old');
      await File(
        p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'),
      ).writeAsString('זה בכלל לא zstd');
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
          'compressed': true,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.failed,
      );
      expect(
        File(p.join(talmudDir.path, 'ברכות.pdf')).readAsStringSync(),
        'ישן',
      );
      expect(
        File(p.join(talmudDir.path, '.version')).readAsStringSync(),
        'old',
      );
    });

    test('ארכיון שאינו תואם את ה-sha256 אינו נוגע בתלמוד המותקן', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final talmudDir = Directory(p.join(libraryDir, 'תלמוד בבלי'));
      await talmudDir.create(recursive: true);
      await File(p.join(talmudDir.path, 'ברכות.pdf')).writeAsString('ישן');
      await File(p.join(talmudDir.path, '.version')).writeAsString('old');
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
        'שבת.pdf',
      ]);
      final digest = mirrorSha256('talmud_bavli_latest.tar.zst');
      final replacement = digest.startsWith('0') ? '1' : '0';
      final mismatch = '$replacement${digest.substring(1)}';
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'tag': 'v2',
          'sha256': mismatch,
          'compressed': true,
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(
        File(p.join(talmudDir.path, 'ברכות.pdf')).readAsStringSync(),
        'ישן',
      );
      expect(File(p.join(talmudDir.path, 'שבת.pdf')).existsSync(), isFalse);
      expect(
        File(p.join(talmudDir.path, '.version')).readAsStringSync(),
        'old',
      );
      expect(
        File(
          p.join(libraryDir, 'talmud_bavli_latest.tar.zst.tar'),
        ).existsSync(),
        isFalse,
      );
    });

    test('חילוץ שנכשל באמצע משאיר את התלמוד והסימון הקודמים', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
        'שבת.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
          'compressed': true,
        },
      });
      final talmudDir = Directory(p.join(libraryDir, 'תלמוד בבלי'));
      await talmudDir.create(recursive: true);
      await File(p.join(talmudDir.path, 'ברכות.pdf')).writeAsString('ישן');
      await File(p.join(talmudDir.path, '.version')).writeAsString('old');
      await File(
        p.join(talmudDir.path, 'שבת.pdf', 'חוסם'),
      ).create(recursive: true);

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.failed,
      );
      expect(report.errors[CompanionAsset.talmud], isNotNull);
      expect(
        File(p.join(talmudDir.path, 'ברכות.pdf')).readAsStringSync(),
        'ישן',
      );
      expect(report.delivered, isNot(contains(CompanionAsset.talmud)));
      expect(
        File(p.join(talmudDir.path, '.version')).readAsStringSync(),
        'old',
      );
      expect(
        File(p.join(talmudDir.path, '.version.contents')).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(libraryDir, 'talmud_bavli_latest.tar.zst.tar'),
        ).existsSync(),
        isFalse,
      );
      expect(await pending(), contains(CompanionAsset.talmud));
    });

    /// **issue #33.** הפרדיקט שאל רק את `.version`, ולכן תיקייה שנשאר בה
    /// קובץ אחד מתוך כל הש"ס נקראה "מעודכנת" — ומשמר ה-`delivered` בלע גם
    /// את זה, כי "קיים" נמדד באותו סימון עצמו.
    test('קובץ PDF שנמחק מתחת לסימון תקין מחזיר את התלמוד להצעה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
        'שבת.pdf',
        'בבא בתרא.pdf',
      ]);
      final digest = mirrorSha256('talmud_bavli_latest.tar.zst');
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': digest,
          'compressed': true,
        },
      });
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      final delivered = {CompanionAsset.talmud: digest};
      expect(await pending(delivered), isEmpty);

      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      File(p.join(talmudDir, 'ברכות.pdf')).deleteSync();
      File(p.join(talmudDir, 'שבת.pdf')).deleteSync();

      // הסימון עדיין תקין ובכל זאת התוכן חסר.
      expect(File(p.join(talmudDir, '.version')).readAsStringSync(), digest);
      expect(await pending(delivered), {CompanionAsset.talmud});

      final repair = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        delivered: delivered,
      );
      expect(
        repair.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.installed,
      );
      expect(await pending(delivered), isEmpty);
    });

    test('סריקת התלמוד כוללת תיקיות משנה ומדלגת על קישורים וסימונים', () async {
      const marker = 'v1';
      const name = 'talmud.tar.zst';
      final talmud = p.join(
        libraryDir,
        CompanionAssetsInstaller.talmudFolderName,
      );
      final subdir = await Directory(
        p.join(talmud, 'sub'),
      ).create(recursive: true);
      await File(p.join(mirrorDir, name)).writeAsBytes([1]);
      await writeManifest({
        'talmud': {'fileName': name, 'size': 1, 'tag': marker},
      });
      await File(p.join(talmud, '.version')).writeAsString(marker);
      await File(
        p.join(talmud, '.version.contents'),
      ).writeAsString(jsonEncode({'marker': marker, 'files': 2, 'bytes': 4}));
      await File(p.join(subdir.path, 'first.pdf')).writeAsBytes([1, 2]);
      final external = await File(
        p.join(tempDir.path, 'external.pdf'),
      ).writeAsBytes([3, 4, 5]);
      try {
        await Link(p.join(talmud, 'linked.pdf')).create(external.path);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
        markTestSkipped('Symbolic links are unavailable');
        return;
      }

      const delivered = {CompanionAsset.talmud: marker};
      expect(await pending(delivered), {CompanionAsset.talmud});
      await File(p.join(subdir.path, 'second.pdf')).writeAsBytes([6, 7]);
      expect(await pending(delivered), isEmpty);
    });

    /// הצד השני של אותו מטבע: קובץ ש**נוסף** לתיקייה אינו חוסר, ושורת מפרט
    /// שנשארה מגרסה קודמת אינה נבדקת מול תוכן של גרסה אחרת. שתיהן היו
    /// הצעה שחוזרת בכל פתיחה בלי שדבר ישתנה.
    test('תוספת לתיקייה ומפרט מגרסה קודמת אינם מייצרים הצעה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      writeTalmudArchive(p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'), [
        'ברכות.pdf',
      ]);
      await writeManifest({
        'talmud': {
          'fileName': 'talmud_bavli_latest.tar.zst',
          'size': mirrorSize('talmud_bavli_latest.tar.zst'),
          'sha256': mirrorSha256('talmud_bavli_latest.tar.zst'),
          'compressed': true,
        },
      });
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      final delivered = {
        CompanionAsset.talmud: mirrorSha256('talmud_bavli_latest.tar.zst'),
      };

      final talmudDir = p.join(libraryDir, 'תלמוד בבלי');
      await File(p.join(talmudDir, 'הערות שלי.pdf')).writeAsString('משלי');
      expect(await pending(delivered), isEmpty);

      // מפרט שנכתב עבור סימון אחר — מתעלמים ממנו, לא נכשלים עליו.
      await File(p.join(talmudDir, '.version.contents')).writeAsString(
        jsonEncode({'marker': 'ישן', 'files': 999, 'bytes': 1 << 30}),
      );
      expect(await pending(delivered), isEmpty);
    });

    /// תיקייה שאוצריא עצמה התקינה אין לה מפרט שלנו, ולכן נותרת רק הרצפה:
    /// ה-PDF-ים אינם נדחסים, וחילוץ שלם אינו יכול לשקול רבע מהארכיון.
    group('רצפת הגודל, בהיעדר מפרט', () {
      const archiveBytes = 2 * 1024 * 1024;

      setUp(() async {
        // לא ארכיון אמיתי: הבדיקה הזו נוגעת רק בפרדיקט, ואינה מחלצת.
        await File(
          p.join(mirrorDir, 'talmud_bavli_latest.tar.zst'),
        ).writeAsBytes(Uint8List(archiveBytes));
        await writeManifest({
          'talmud': {
            'fileName': 'talmud_bavli_latest.tar.zst',
            'size': archiveBytes,
            'sha256': 'abc123',
            'compressed': true,
          },
        });
      });

      Future<void> seedTalmudFolder(int bytes) async {
        final dir = Directory(p.join(libraryDir, 'תלמוד בבלי'));
        await dir.create(recursive: true);
        await File(
          p.join(dir.path, 'בבא בתרא.pdf'),
        ).writeAsBytes(Uint8List(bytes));
        await File(p.join(dir.path, '.version')).writeAsString('abc123');
      }

      test('תוכן זעום מול ארכיון גדול חוזר להצעה', () async {
        await seedTalmudFolder(1024);
        expect(await pending(const {CompanionAsset.talmud: 'abc123'}), {
          CompanionAsset.talmud,
        });
      });

      test('תוכן בסדר הגודל של הארכיון אינו מוצע', () async {
        await seedTalmudFolder(archiveBytes);
        expect(await pending(const {CompanionAsset.talmud: 'abc123'}), isEmpty);
      });
    });
  });

  /// **הלולאה של issue הלוג מ-0.14.** המסד מעודכן (`kind=none, 27→27`), ובכל
  /// זאת `status=updateAvailable` בכל פתיחה, כי `companions=true`. הסיבה:
  /// סימוני התלמוד והמילון הם digest/תג ואין ביניהם סדר, ולכן קובץ שאוצריא
  /// עצמה רעננה מהרשת נראה בדיוק כמו קובץ ישן.
  group('קובץ שהוחלף מחוץ ללאנצ׳ר', () {
    setUp(() async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
      });
    });

    test('עדכון נוסף אינו מחזיר מילון שכבר נמסר לגרסת המראה', () async {
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      final target = File(p.join(libraryDir, 'lexical.db'));
      final marker = File('${target.path}.version');
      await target.writeAsString('NEW DICTIONARY');
      await marker.writeAsString('v7');

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        delivered: const {CompanionAsset.dictionary: 'v2'},
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.alreadyUpToDate,
      );
      expect(await target.readAsString(), 'NEW DICTIONARY');
      expect(await marker.readAsString(), 'v7');
    });

    test(
      'מראה שכבר נמסרה כאן אינה מוצעת שוב אחרי שאוצריא החליפה את הקובץ',
      () async {
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(report.delivered[CompanionAsset.dictionary], 'v2');
        final delivered = {CompanionAsset.dictionary: 'v2'};

        // אוצריא הורידה מהרשת מילון אחר וכתבה סימון משלה.
        await File(
          p.join(libraryDir, 'lexical.db.version'),
        ).writeAsString('v7');

        // בלי הרשומה זו הייתה הצעה שחוזרת בכל פתיחה — ולחיצה עליה הייתה
        // מורידה את המילון בחזרה ל-v2.
        expect(await pending(), {CompanionAsset.dictionary});
        expect(await pending(delivered), isEmpty);
      },
    );

    test('פריט שנמחק אחרי שנמסר כן חוזר להצעה', () async {
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      final delivered = {CompanionAsset.dictionary: 'v2'};
      expect(await pending(delivered), isEmpty);

      await File(p.join(libraryDir, 'lexical.db')).delete();
      expect(await pending(delivered), {CompanionAsset.dictionary});
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        delivered: delivered,
      );
      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
    });

    test('מראה חדשה יותר מוצעת גם אחרי שנמסרה קודמת', () async {
      await installer.install(mirrorDir: mirrorDir, dbPath: dbPath);
      final delivered = {CompanionAsset.dictionary: 'v2'};
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('NEWER');
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 5, 'tag': 'v3'},
      });

      expect(await pending(delivered), {CompanionAsset.dictionary});
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        delivered: delivered,
      );
      expect(report.delivered[CompanionAsset.dictionary], 'v3');
    });
  });

  /// רשומה שהקובץ שלה לא נסע לכונן: כהצעה היא הייתה חוזרת בכל פתיחה ונכשלת
  /// בכל לחיצה, כי אין כאן ממה להתקין.
  test('רשומה שהקובץ שלה חסר במראה מדווחת כחסרה ולא כהצעה', () async {
    await writeManifest({
      'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
    });

    final report = await installer.pendingWork(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(report.pending, isEmpty);
    expect(report.unavailable, {CompanionAsset.dictionary});
    expect(report.hasPending, isFalse);
  });

  test('רשומה שהקובץ שלה קטוע במראה (אורך שאינו תואם) אינה הצעה', () async {
    await File(p.join(mirrorDir, 'lexical.db')).writeAsString('חלקי');
    await writeManifest({
      'dictionary': {'fileName': 'lexical.db', 'size': 9999, 'tag': 'v2'},
    });

    final report = await installer.pendingWork(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(report.pending, isEmpty);
    expect(report.unavailable, {CompanionAsset.dictionary});
  });

  test('כשל בפריט אחד אינו מונע את השאר', () async {
    // התלמוד מוצהר במניפסט אבל הקובץ חסר במראה; המילון קיים ותקין.
    await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
    await writeManifest({
      'talmud': {
        'fileName': 'talmud_bavli_latest.tar.zst',
        'size': 1,
        'tag': 'v1',
        'compressed': true,
      },
      'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
    });

    final report = await installer.install(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(
      report.outcomes[CompanionAsset.talmud],
      CompanionInstallOutcome.failed,
    );
    expect(
      report.outcomes[CompanionAsset.dictionary],
      CompanionInstallOutcome.installed,
    );
    expect(File(p.join(libraryDir, 'lexical.db')).existsSync(), isTrue);
  });

  for (final verified in [false, true]) {
    test('zstd תקין עם TAR פגום: אימות המקור הוא $verified', () async {
      if (bindings == null) {
        markTestSkipped('libzstd unavailable');
        return;
      }
      final source = File(p.join(mirrorDir, 'talmud.tar.zst'));
      final malformedTar = Uint8List(512)..[0] = 1;
      await source.writeAsBytes(compressWithZstd(bindings, malformedTar));
      await writeManifest({
        'talmud': {
          'fileName': 'talmud.tar.zst',
          'size': source.lengthSync(),
          'tag': 'new',
          'compressed': true,
          if (verified) 'sha256': mirrorSha256('talmud.tar.zst'),
        },
      });
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.talmud],
        CompanionInstallOutcome.failed,
      );
      final error = report.errors[CompanionAsset.talmud]! as FormatException;
      expect(
        error.message,
        verified
            ? AppL10n.strings.libraryDomain.companionExtractionFailed(
                CompanionAssetsInstaller.talmudFolderName,
              )
            : AppL10n.strings.libraryDomain.localFileHashMismatch(source.path),
      );
      expect(source.existsSync(), verified);
    });

    test('קטלוג לא תקין ב-zstd תקין: אימות המקור הוא $verified', () async {
      if (bindings == null) {
        markTestSkipped('libzstd unavailable');
        return;
      }
      final source = File(p.join(mirrorDir, 'catalog.db.zst'));
      await source.writeAsBytes(compressWithZstd(bindings, Uint8List(128)));
      await writeManifest({
        'catalog': {
          'fileName': 'catalog.db.zst',
          'size': source.lengthSync(),
          'version': 2,
          'compressed': true,
          if (verified) 'sha256': mirrorSha256('catalog.db.zst'),
        },
      });
      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );
      expect(
        report.outcomes[CompanionAsset.catalog],
        CompanionInstallOutcome.failed,
      );
      expect(
        (report.errors[CompanionAsset.catalog]! as FormatException).message,
        verified
            ? AppL10n.strings.libraryDomain.companionExtractionFailed(
                AppL10n.strings.libraryDomain.companionCatalogName,
              )
            : AppL10n.strings.libraryDomain.localFileHashMismatch(source.path),
      );
      expect(source.existsSync(), verified);
    });
  }

  test('קטלוג עם כותרת SQLite תקינה ודף פגום נשלח לתיקון', () async {
    if (bindings == null) {
      markTestSkipped('libzstd unavailable');
      return;
    }
    final raw = File(p.join(tempDir.path, 'catalog-input.db'));
    final db = sqlite3.sqlite3.open(raw.path);
    db.execute('CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT)');
    db.execute("INSERT INTO books VALUES (1, 'book')");
    db.close();
    final bytes = await raw.readAsBytes();
    bytes[100] = 0xFF;
    final source = File(p.join(mirrorDir, 'catalog.db.zst'));
    await source.writeAsBytes(compressWithZstd(bindings, bytes));
    await writeManifest({
      'catalog': {
        'fileName': 'catalog.db.zst',
        'size': source.lengthSync(),
        'version': 2,
        'compressed': true,
      },
    });
    final report = await installer.install(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(
      report.outcomes[CompanionAsset.catalog],
      CompanionInstallOutcome.failed,
    );
    expect(
      (report.errors[CompanionAsset.catalog]! as FormatException).message,
      AppL10n.strings.libraryDomain.localFileHashMismatch(source.path),
    );
    expect(source.existsSync(), isFalse);
    expect(
      File(p.join(libraryDir, 'otzar-HB_catalog.db')).existsSync(),
      isFalse,
    );
  });

  test('קישור חיצוני שמצביע לתוך המראה אינו מתיר מחיקה מחוץ לה', () async {
    final source = File(p.join(mirrorDir, 'lexical.db'));
    await source.writeAsString('BAD');
    final link = Link(p.join(tempDir.path, 'external-link.db'));
    await link.create(source.path);
    final sidecar = File(PatchDownloader.resumeSidecarPath(link.path));
    await sidecar.writeAsString('outside');
    await writeManifest({
      'dictionary': {
        'fileName': link.path,
        'size': 3,
        'tag': 'new',
        'sha256': sha256.convert(utf8.encode('NEW')).toString(),
      },
    });
    final report = await installer.install(
      mirrorDir: mirrorDir,
      dbPath: dbPath,
    );
    expect(
      report.outcomes[CompanionAsset.dictionary],
      CompanionInstallOutcome.failed,
    );
    expect(link.existsSync(), isTrue);
    expect(await sidecar.readAsString(), 'outside');
    expect(await source.readAsString(), 'BAD');
  }, testOn: '!windows');

  group('אימות הקובץ שבמראה לפני ההתקנה', () {
    late File target;
    late File marker;

    setUp(() async {
      target = File(p.join(libraryDir, 'lexical.db'));
      marker = File('${target.path}.version');
      await target.writeAsString('OLD');
      await marker.writeAsString('v1');
    });

    test('תוכן שאינו תואם את ה-sha256 אינו מחליף את המילון', () async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v2',
          'sha256':
              'e3cc57e193d6512e6debf0e925febe757e87e85d66150a2f212aa8641940b027',
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(await target.readAsString(), 'OLD');
      expect(await marker.readAsString(), 'v1');
      expect(File('${target.path}.new').existsSync(), isFalse);
      expect(
        (report.errors[CompanionAsset.dictionary]! as FormatException).message,
        AppL10n.strings.libraryDomain.localFileHashMismatch(
          p.join(mirrorDir, 'lexical.db'),
        ),
      );
    });

    for (final readOnly in [true, false]) {
      test(
        'עותק פגום וסימון האימות נשמרים רק במראה לקריאה בלבד: $readOnly',
        () async {
          final source = File(p.join(mirrorDir, 'lexical.db'));
          await source.writeAsString('BAD');
          final sidecar = File(PatchDownloader.resumeSidecarPath(source.path));
          await sidecar.writeAsString('verified');
          await writeManifest({
            'dictionary': {
              'fileName': 'lexical.db',
              'size': 3,
              'tag': 'v2',
              'sha256': sha256.convert(utf8.encode('NEW')).toString(),
            },
          });
          final report = await CompanionAssetsInstaller(
            mirrorReadOnly: readOnly,
          ).install(mirrorDir: mirrorDir, dbPath: dbPath);
          expect(
            report.outcomes[CompanionAsset.dictionary],
            CompanionInstallOutcome.failed,
          );
          expect(await target.readAsString(), 'OLD');
          expect(await marker.readAsString(), 'v1');
          expect(source.existsSync(), readOnly);
          expect(sidecar.existsSync(), readOnly);
          if (readOnly) {
            expect(await source.readAsString(), 'BAD');
            expect(await sidecar.readAsString(), 'verified');
          }
        },
      );
    }

    test(
      'מניפסט שמצביע מחוץ למראה אינו מתיר למחוק את המקור או ה-sidecar',
      () async {
        final source = File(p.join(p.dirname(mirrorDir), 'outside.db'));
        await source.writeAsString('BAD');
        final sidecar = File(PatchDownloader.resumeSidecarPath(source.path));
        await sidecar.writeAsString('outside verification');
        await writeManifest({
          'dictionary': {
            'fileName': '../outside.db',
            'size': 3,
            'tag': 'v2',
            'sha256': sha256.convert(utf8.encode('NEW')).toString(),
          },
        });
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(
          report.outcomes[CompanionAsset.dictionary],
          CompanionInstallOutcome.failed,
        );
        expect(source.existsSync(), isTrue);
        expect(sidecar.existsSync(), isTrue);
        expect(await source.readAsString(), 'BAD');
        expect(await sidecar.readAsString(), 'outside verification');
      },
    );

    test(
      'קישור במראה אינו מתיר למחוק מקור חיצוני או את סימון האימות',
      () async {
        final source = File(p.join(tempDir.path, 'outside.db'));
        await source.writeAsString('BAD');
        final link = Link(p.join(mirrorDir, 'linked.db'));
        await link.create(source.path);
        final sidecar = File(PatchDownloader.resumeSidecarPath(link.path));
        await sidecar.writeAsString('verified');
        await writeManifest({
          'dictionary': {
            'fileName': 'linked.db',
            'size': 3,
            'tag': 'v2',
            'sha256': sha256.convert(utf8.encode('NEW')).toString(),
          },
        });
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
        );
        expect(
          report.outcomes[CompanionAsset.dictionary],
          CompanionInstallOutcome.failed,
        );
        expect(await source.readAsString(), 'BAD');
        expect(link.existsSync(), isTrue);
        expect(await sidecar.readAsString(), 'verified');
      },
      testOn: '!windows',
    );

    test(
      'קריאה שנייה מצליחה אחרי כשל תוכן זמני אינה מוחקת קובץ תקין',
      () async {
        final source = File(p.join(mirrorDir, 'lexical.db'));
        await source.writeAsString('BAD');
        await writeManifest({
          'dictionary': {
            'fileName': 'lexical.db',
            'size': 3,
            'tag': 'v2',
            'sha256': sha256.convert(utf8.encode('NEW')).toString(),
          },
        });
        var repaired = false;
        final report = await installer.install(
          mirrorDir: mirrorDir,
          dbPath: dbPath,
          onProgress: (_, done, total) {
            if (!repaired && done == total && done > 0) {
              repaired = true;
              source.writeAsStringSync('NEW');
            }
          },
        );
        expect(
          report.outcomes[CompanionAsset.dictionary],
          CompanionInstallOutcome.installed,
        );
        expect(await source.readAsString(), 'NEW');
        expect(await target.readAsString(), 'NEW');
      },
    );

    for (final error in [
      const ZstdCancelledException('cancelled'),
      const ZstdOutputLimitExceeded(1, 'output limit'),
      const ZstdResourceException('resources'),
      const FileSystemException('output unavailable'),
      StateError('progress callback'),
    ]) {
      test(
        'כשל שאינו פגם בתוכן נשמר בלי מחיקה או ניסיון חוזר: ${error.runtimeType}',
        () async {
          final source = File(p.join(mirrorDir, 'lexical.db'));
          await source.writeAsString('NEW');
          final sidecar = File(PatchDownloader.resumeSidecarPath(source.path));
          await sidecar.writeAsString('verified');
          await writeManifest({
            'dictionary': {'fileName': 'lexical.db', 'size': 3, 'tag': 'v2'},
          });
          var callbacks = 0;
          final report = await installer.install(
            mirrorDir: mirrorDir,
            dbPath: dbPath,
            onProgress: (_, done, __) {
              if (done > 0) {
                callbacks++;
                throw error;
              }
            },
          );
          expect(report.errors[CompanionAsset.dictionary], same(error));
          expect(callbacks, 1);
          expect(await source.readAsString(), 'NEW');
          expect(await sidecar.readAsString(), 'verified');
          expect(await target.readAsString(), 'OLD');
        },
      );
    }

    test('קובץ קטוע במראה אינו מחליף את המילון', () async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEX');
      await writeManifest({
        'dictionary': {'fileName': 'lexical.db', 'size': 7, 'tag': 'v2'},
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(await target.readAsString(), 'OLD');
      expect(await marker.readAsString(), 'v1');
    });

    test('קטלוג שתוכנו אינו תואם את ה-sha256 אינו מותקן', () async {
      await File(
        p.join(mirrorDir, 'otzar-HB_catalog.db'),
      ).writeAsString('CATALOG');
      await writeManifest({
        'catalog': {
          'fileName': 'otzar-HB_catalog.db',
          'size': 7,
          'version': 42,
          'sha256':
              'e3cc57e193d6512e6debf0e925febe757e87e85d66150a2f212aa8641940b027',
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.catalog],
        CompanionInstallOutcome.failed,
      );
      expect(report.delivered, isEmpty);
      expect(
        File(p.join(libraryDir, 'otzar-HB_catalog.db')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(libraryDir, 'otzar-HB_catalog.db.new')).existsSync(),
        isFalse,
      );
    });

    test('תוכן שתואם את ה-sha256 מותקן', () async {
      await File(p.join(mirrorDir, 'lexical.db')).writeAsString('LEXICAL');
      await writeManifest({
        'dictionary': {
          'fileName': 'lexical.db',
          'size': 7,
          'tag': 'v2',
          'sha256': mirrorSha256('lexical.db'),
        },
      });

      final report = await installer.install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
      );

      expect(
        report.outcomes[CompanionAsset.dictionary],
        CompanionInstallOutcome.installed,
      );
      expect(await target.readAsString(), 'LEXICAL');
    });
  });
}
