import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/semantic_catalog_support.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart'
    show OtzariaCapabilities, OtzariaDataRoot;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'support/biographies_fixture.dart';
import 'support/db_fixtures.dart';
import 'support/semantic_fixtures.dart';
import 'support/zstd_fixtures.dart';

/// ה-landmine המרכזי של החבילה: **אין נפילה לרשת**. `checkForUpdate` ו-
/// `applyUpdate` קוראים מהמראה המקומית תמיד, גם כשהמכונה מקוונת — ולכן כל
/// בדיקה כאן רצה בתוך [HttpOverrides] שכל שימוש ב-HTTP בתוכו זורק. אם מישהו
/// יחזיר את הנפילה ל-`GithubLibraryReleaseClient`, הבדיקות כאן ייפלו.
void main() {
  final bindings = nativeZstd();

  late Directory tempDir;
  late String dataDir;
  late String mirrorDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('library-manager-test-');
    dataDir = p.join(tempDir.path, 'OtzariaData');
    mirrorDir = p.join(dataDir, 'mirror', 'library');
    await Directory(dataDir).create(recursive: true);
  });

  String catalogExecutable() => p.join(tempDir.path, 'app', 'otzaria');

  Future<void> writeCatalogBundle({
    bool supported = true,
    bool keyed = false,
  }) async {
    final root = semanticCatalogAssetsRoot(
      catalogExecutable(),
      operatingSystem: 'linux',
    )!;
    final bytes = const StandardMessageCodec().encodeMessage({
      if (supported)
        'assets/semantic/catalog.json': [
          {'asset': 'assets/semantic/catalog.json'},
        ],
    })!;
    await Directory(root).create(recursive: true);
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    await File(
      p.join(root, 'assets', 'semantic', 'catalog.json'),
    ).create(recursive: true);
    await File(
      p.join(root, 'assets', 'semantic', 'catalog.json'),
    ).writeAsString(
      (keyed ? FixtureModel('k', '-keyed-') : fixtureModel).catalogJson(),
    );
  }

  tearDown(() async {
    AppL10n.use(AppLanguage.hebrew);
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {
        // קובץ שעדיין נעול — לא מפילים בדיקה על ניקוי.
      }
    }
  });

  /// כותב מראה מקומית בדיוק במבנה ש-`LibraryMirrorExporter` מייצר:
  /// `releases.json` + `assets/<tag>/<name>` עם כתובות **יחסיות**.
  Future<void> writeMirror({
    required String tag,
    Uint8List? compressedDb,
    bool prerelease = false,
  }) async {
    final assets = <Map<String, dynamic>>[];
    if (compressedDb != null) {
      final relative = p.join('assets', tag, 'seforim.db.zst');
      final file = File(p.join(mirrorDir, relative));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(compressedDb, flush: true);
      assets.add({
        'name': 'seforim.db.zst',
        'downloadUrl': relative,
        'size': compressedDb.length,
        'id': 777,
      });
    }
    await Directory(mirrorDir).create(recursive: true);
    await File(p.join(mirrorDir, 'releases.json')).writeAsString(
      jsonEncode({
        'formatVersion': 1,
        'exportedAt': DateTime.now().toIso8601String(),
        'releases': [
          {
            'tag': tag,
            'isPrerelease': prerelease,
            'isDraft': false,
            'assets': assets,
          },
        ],
      }),
    );
  }

  var builtDbCount = 0;
  Uint8List buildRealDb(int dbVersion) =>
      buildVersionOnlyDb(tempDir.path, dbVersion);

  /// מתקין DB קיים בתיקייה זמנית ומצביע עליו כנתיב המותאם אישית, כדי
  /// שהאיתור יהיה דטרמיניסטי ולא יפגוש אוצריא אמיתית של המפתח.
  Future<String> installExistingDb(int dbVersion, {String? appliedTag}) async {
    final dbPath = p.join(tempDir.path, 'books', 'seforim.db');
    await Directory(p.dirname(dbPath)).create(recursive: true);
    File(dbPath).writeAsBytesSync(buildRealDb(dbVersion));
    final store = LibraryStateStore(p.join(dataDir, 'library_state.json'));
    await store.saveCustomDbPath(dbPath);
    if (appliedTag != null) {
      await store.saveAppliedRelease(tag: appliedTag, dbVersion: dbVersion);
    }
    return dbPath;
  }

  Map<String, String> hermeticEnvironment() => {
    'HOME': p.join(tempDir.path, 'home'),
  };

  LibraryManager hermeticManager({
    OtzariaSettingsReader settingsReader = const OtzariaSettingsReader(),
    bool mirrorReadOnly = false,
  }) => LibraryManager(
    dataDir: dataDir,
    operatingSystem: 'linux',
    processGuard: const _NeverRunningGuard(),
    environment: hermeticEnvironment(),
    settingsReader: settingsReader,
    mirrorReadOnly: mirrorReadOnly,
  );

  Uint8List buildPatchableDb(int dbVersion, List<List> rows) =>
      buildSchema2Db(tempDir.path, dbVersion, rows);

  PatchEdge buildPatchEdge({
    required int from,
    required int to,
    required List<List> upsertRows,
    int toSchemaVersion = 2,
  }) => buildSchema2PatchEdge(
    bindings!,
    tempDir.path,
    from: from,
    to: to,
    upsertRows: upsertRows,
    toSchemaVersion: toSchemaVersion,
  );

  LibraryUpdateCheckResult freshCheck(String dbPath) {
    final compressed = p.join(tempDir.path, 'fresh-${builtDbCount++}.db.zst');
    File(compressed).writeAsBytesSync(
      compressWithZstd(bindings!, buildRealDb(5)),
      flush: true,
    );
    return LibraryUpdateCheckResult(
      dbPath: dbPath,
      isFreshInstall: true,
      latestVersion: 5,
      latestContentTag: 'v5',
      plan: LibraryUpdatePlan.fullDownload(
        localVersion: 0,
        targetVersion: 5,
        asset: ReleaseAsset(
          name: 'seforim.db.zst',
          downloadUrl: compressed,
          size: File(compressed).lengthSync(),
        ),
        releaseTag: 'v5',
      ),
    );
  }

  /// **הלולאה שהלוג מ-0.14 תיעד:** `kind=none local=27 target=27` ובכל זאת
  /// `status=updateAvailable`, כי `companions=true` — בכל פתיחה מחדש.
  group('קבצים נלווים אינם מציעים עדכון בלי סוף', () {
    /// מראה עם מילון בלבד: הקטן משלושת הפריטים, ובלי zstd.
    Future<void> writeCompanionMirror({
      required String tag,
      required String content,
    }) async {
      final dir = p.join(dataDir, 'mirror', 'companions');
      await Directory(dir).create(recursive: true);
      await File(p.join(dir, 'lexical.db')).writeAsString(content);
      await File(p.join(dir, 'companions.json')).writeAsString(
        jsonEncode({
          'formatVersion': 1,
          'exportedAt': DateTime.now().toIso8601String(),
          'dictionary': {
            'fileName': 'lexical.db',
            'size': utf8.encode(content).length,
            'tag': tag,
          },
        }),
      );
    }

    test('אחרי התקנה, קובץ שאוצריא החליפה מהרשת אינו מחזיר את ההצעה', () async {
      final dbPath = await installExistingDb(27, appliedTag: 'v27');
      await writeMirror(tag: 'v27');
      await writeCompanionMirror(tag: 'v2', content: 'LEXICAL');

      final manager = hermeticManager();
      addTearDown(manager.dispose);

      // המסד מעודכן, ורק המילון ממתין — וזה נאמר בשמו.
      final first = await manager.checkForUpdate();
      expect(first.dbUpdateAvailable, isFalse);
      expect(first.pendingCompanions, {CompanionAsset.dictionary});

      await manager.applyUpdate(first);
      expect((await manager.checkForUpdate()).updateAvailable, isFalse);

      // אוצריא הורידה מהרשת מילון אחר וכתבה סימון משלה. עד עכשיו זה נראה
      // בדיוק כמו מילון ישן: הצעה בכל פתיחה, ולחיצה שמורידה אותו אחורה.
      await File(
        p.join(p.dirname(dbPath), 'lexical.db.version'),
      ).writeAsString('v7');

      final after = await manager.checkForUpdate();
      expect(after.pendingCompanions, isEmpty);
      expect(after.updateAvailable, isFalse);

      await manager.applyUpdate(first);
      expect(
        await File(
          p.join(p.dirname(dbPath), 'lexical.db.version'),
        ).readAsString(),
        'v7',
      );
      expect((await manager.checkForUpdate()).pendingCompanions, isEmpty);
    });

    for (final readOnly in [true, false]) {
      test('mirrorReadOnly מגיע גם להתקנת הנלווים: $readOnly', () async {
        await installExistingDb(27, appliedTag: 'v27');
        await writeMirror(tag: 'v27');
        await writeCompanionMirror(tag: 'v2', content: 'BAD');
        final dir = p.join(dataDir, 'mirror', 'companions');
        final source = File(p.join(dir, 'lexical.db'));
        final sidecar = File(PatchDownloader.resumeSidecarPath(source.path));
        await sidecar.writeAsString('verified');
        final manifestFile = File(
          p.join(dir, CompanionMirrorManifest.fileName),
        );
        final manifest = jsonDecode(await manifestFile.readAsString()) as Map;
        (manifest['dictionary'] as Map)['sha256'] = 'a' * 64;
        await manifestFile.writeAsString(jsonEncode(manifest));
        final manager = hermeticManager(mirrorReadOnly: readOnly);
        addTearDown(manager.dispose);
        final warnings = <Object>[];
        await _withoutNetwork((_) async {
          final check = await manager.checkForUpdate();
          expect(check.pendingCompanions, {CompanionAsset.dictionary});
          await manager.applyUpdate(
            check,
            onCompanionWarning: (_, error) => warnings.add(error),
          );
        });
        expect(warnings, [isA<FormatException>()]);
        expect(source.existsSync(), readOnly);
        expect(sidecar.existsSync(), readOnly);
      });
    }

    test('עדכון ביוגרפיות מהכונן ללא רשת וללא עדכון מסד הספרים', () async {
      final dbPath = await installExistingDb(27, appliedTag: 'v27');
      final originalDb = await File(dbPath).readAsBytes();
      await writeMirror(tag: 'v27');
      final root = Directory(
        p.join(tempDir.path, 'home', '.local', 'share', 'otzaria'),
      );
      await root.create(recursive: true);
      final updated = File(p.join(root.path, 'biographies-app.json.gz'));
      final marker = File('${updated.path}.version');
      await updated.writeAsBytes(biographyBundle('v0.4.1', id: 'old'));
      await marker.writeAsString('v0.4.1');
      final current = biographyBundle('v0.5.0');
      final digest = crypto.sha256.convert(current).toString();
      final mirror = Directory(p.join(dataDir, 'mirror', 'companions'));
      await mirror.create(recursive: true);
      final entry = CompanionMirrorEntry(
        fileName: 'biographies-$digest.json.gz',
        size: current.length,
        sha256: digest,
        tag: 'v0.5.0',
      );
      await File(p.join(mirror.path, entry.fileName)).writeAsBytes(current);
      await File(
        p.join(mirror.path, CompanionMirrorManifest.fileName),
      ).writeAsString(
        jsonEncode(
          CompanionMirrorManifest(
            entries: {CompanionAsset.biographies: entry},
          ).toJson(),
        ),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager(mirrorReadOnly: true);
        addTearDown(manager.dispose);
        final check = await manager.checkForUpdate();
        expect(check.dbUpdateAvailable, isFalse);
        expect(check.pendingCompanions, {CompanionAsset.biographies});
        final warnings = <Object>[];
        await manager.applyUpdate(
          check,
          onCompanionWarning: (_, e) => warnings.add(e),
        );
        expect(warnings, isEmpty);
        expect(await updated.readAsBytes(), current);
        expect(await marker.readAsString(), 'v0.5.0');
        expect(await File(dbPath).readAsBytes(), originalDb);
        expect(
          File(
            p.join(p.dirname(dbPath), 'biographies-app.json.gz'),
          ).existsSync(),
          isFalse,
        );
        expect((await manager.checkForUpdate()).updateAvailable, isFalse);

        // The alias table is maintained in a different repository: a map-only
        // update must reach an offline machine on the same book and bio versions.
        const links = BiographyMapFixture();
        final linkEntry = CompanionMirrorEntry(
          fileName: 'author-biographies-${links.blob}.json',
          size: links.bytes.length,
          sha256: crypto.sha256.convert(links.bytes).toString(),
          version: DateTime.parse(links.date).millisecondsSinceEpoch ~/ 1000,
          tag: links.commit,
        );
        await File(
          p.join(mirror.path, linkEntry.fileName),
        ).writeAsBytes(links.bytes);
        await File(
          p.join(mirror.path, CompanionMirrorManifest.fileName),
        ).writeAsString(
          jsonEncode(
            CompanionMirrorManifest(
              entries: {
                CompanionAsset.biographies: entry,
                CompanionAsset.biographyLinks: linkEntry,
              },
            ).toJson(),
          ),
        );
        final mapOnly = await manager.checkForUpdate();
        expect(mapOnly.dbUpdateAvailable, isFalse);
        expect(mapOnly.pendingCompanions, {CompanionAsset.biographyLinks});
        await manager.applyUpdate(mapOnly);
        expect(
          await File(
            p.join(root.path, 'author_biographies.json'),
          ).readAsBytes(),
          links.bytes,
        );
        expect(await updated.readAsBytes(), current);
        expect(await marker.readAsString(), 'v0.5.0');
        expect((await manager.checkForUpdate()).updateAvailable, isFalse);
      });
    });

    test('רשומה שהקובץ שלה חסר במראה אינה הצעה, אבל כן מדווחת', () async {
      await installExistingDb(27, appliedTag: 'v27');
      await writeMirror(tag: 'v27');
      await writeCompanionMirror(tag: 'v2', content: 'LEXICAL');
      await File(
        p.join(dataDir, 'mirror', 'companions', 'lexical.db'),
      ).delete();

      final manager = hermeticManager();
      addTearDown(manager.dispose);

      final check = await manager.checkForUpdate();
      expect(check.pendingCompanions, isEmpty);
      expect(check.unavailableCompanions, {CompanionAsset.dictionary});
      expect(check.updateAvailable, isFalse);
    });
  });

  group('mirrorDir / hasMirror', () {
    test('המראה יושבת תמיד באותו מקום יחסית לתיקיית הנתונים', () {
      final manager = hermeticManager();
      expect(manager.mirrorDir, p.join(dataDir, 'mirror', 'library'));
      manager.dispose();
    });

    test('hasMirror נשען על releases.json, לא על קיום התיקייה', () async {
      final manager = hermeticManager();
      expect(await manager.hasMirror, isFalse);

      // תיקייה + נכסים בלי המניפסט = הורדה שנקטעה, לא מראה שמישה.
      await Directory(
        p.join(mirrorDir, 'assets', 'v5'),
      ).create(recursive: true);
      await File(
        p.join(mirrorDir, 'assets', 'v5', 'seforim.db.zst'),
      ).writeAsString('חלקי');
      expect(await manager.hasMirror, isFalse);

      await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));
      expect(await manager.hasMirror, isTrue);
      manager.dispose();
    });
  });

  group('אין נפילה לרשת', () {
    test(
      'בלי מראה — LibraryMirrorMissingException, בלי שום פנייה לרשת',
      () async {
        await _withoutNetwork((created) async {
          final manager = hermeticManager();
          await expectLater(
            manager.checkForUpdate(),
            throwsA(
              isA<LibraryMirrorMissingException>().having(
                (e) => e.mirrorDir,
                'mirrorDir',
                manager.mirrorDir,
              ),
            ),
          );
          manager.dispose();
          // הלקוח של GitHub אכן נוצר בבנאי — אבל אף פעולה לא בוצעה דרכו.
          expect(created(), greaterThan(0));
        });
      },
    );

    test(
      'גרסת המסד המקומי נקראת גם בלי מראה — בחירה ידנית לפני הורדה',
      () async {
        await installExistingDb(17);
        final manager = hermeticManager();
        addTearDown(manager.dispose);

        // הבדיקה נכשלת (אין מראה), אבל הגרסה שנקראה מהמסד לא הולכת לאיבוד.
        await expectLater(
          manager.checkForUpdate(),
          throwsA(isA<LibraryMirrorMissingException>()),
        );

        expect((await manager.readLocalVersion())?.dbVersion, 17);
      },
    );

    test('בלי מסד כלל — readLocalVersion מחזירה null ולא זורקת', () async {
      final manager = hermeticManager();
      addTearDown(manager.dispose);

      expect(await manager.readLocalVersion(), isNull);
    });

    test('ההודעה של LibraryMirrorMissingException מגיעה מ-otzaria_l10n', () {
      const exception = LibraryMirrorMissingException(r'C:\mirror');

      AppL10n.use(AppLanguage.english);
      expect(
        exception.toString(),
        AppL10n.stringsFor(AppLanguage.english).libraryDomain.mirrorMissing,
      );
      AppL10n.use(AppLanguage.hebrew);
      expect(
        exception.toString(),
        AppL10n.stringsFor(AppLanguage.hebrew).libraryDomain.mirrorMissing,
      );
    });

    test('מחיקת releases.json בלבד מחזירה את המראה למצב "חסרה"', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      await installExistingDb(5);
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        await manager.checkForUpdate(); // עובד כל עוד המניפסט קיים

        File(p.join(mirrorDir, 'releases.json')).deleteSync();
        await expectLater(
          manager.checkForUpdate(),
          throwsA(isA<LibraryMirrorMissingException>()),
        );
        manager.dispose();
      });
    });

    // issue #127: כונן שמערכת הקבצים שלו נפגמה — בייטים שאינם UTF-8 בכלל.
    for (final (name, bytes) in [
      ('בייטים שאינם UTF-8', [0x52, 0x49, 0x46, 0x46, 0xFF, 0xFE, 0x00, 0xC3]),
      ('JSON בצורה לא צפויה', utf8.encode('[1, 2]')),
      (
        'שדה מסוג שגוי',
        utf8.encode('{"releases": [{"tag": 5, "assets": []}]}'),
      ),
    ]) {
      test(
        'releases.json פגום ($name) — LibraryMirrorDamagedException',
        () async {
          await Directory(mirrorDir).create(recursive: true);
          await File(p.join(mirrorDir, 'releases.json')).writeAsBytes(bytes);

          await _withoutNetwork((_) async {
            final manager = hermeticManager();
            addTearDown(manager.dispose);
            AppL10n.use(AppLanguage.english);
            await expectLater(
              manager.checkForUpdate(),
              throwsA(
                isA<LibraryMirrorDamagedException>()
                    .having((e) => e.mirrorDir, 'mirrorDir', manager.mirrorDir)
                    .having((e) => e.detail, 'detail', isNotEmpty)
                    .having(
                      (e) => e.toString(),
                      'toString',
                      AppL10n.stringsFor(
                        AppLanguage.english,
                      ).libraryDomain.mirrorDamaged,
                    ),
              ),
            );
          });
        },
      );
    }
  });

  group('checkForUpdate — קורא מהמראה בלבד', () {
    test(
      'התקנה טרייה מצביעה על מיקום ברירת המחדל של אוצריא ומתכננת הורדה מלאה',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        await writeMirror(
          tag: 'v5',
          compressedDb: compressWithZstd(bindings, buildRealDb(5)),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          final check = await manager.checkForUpdate();

          expect(check.isFreshInstall, isTrue);
          expect(check.needsManualDbPath, isFalse);
          // המסד מותקן למיקום שאוצריא עצמה מחפשת בו, **לא** לתיקיית הלאנצ'ר:
          // לאנצ'ר שרץ מכונן נייד היה מתקין עליו את הספרייה, והיא הייתה
          // נוסעת איתו ונעלמת מהמחשב ברגע שנשלף.
          expect(check.dbPath, isNot(startsWith(dataDir)));
          expect(check.dbPath, await manager.installDbPath());
          expect(
            check.dbPath,
            p.posix.join(
              LibraryDbLocator.defaultDbDirs(
                operatingSystem: 'linux',
                environment: hermeticEnvironment(),
              ).first,
              'seforim.db',
            ),
          );
          expect(check.localVersion!.hasVersionMeta, isFalse);
          expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
          expect(check.latestContentTag, 'v5');
          expect(check.updateAvailable, isTrue);
          manager.dispose();
        });
      },
    );

    test(
      'DB עדכני בלי tag ידוע = "מעודכן" — לא מציעים 1GB על סמך ניחוש',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        // מסד שלא הותקן דרך הלאנצ'ר: אין appliedReleaseTag בכלל.
        await installExistingDb(5);
        await writeMirror(
          tag: 'v5-fixed',
          compressedDb: compressWithZstd(bindings, buildRealDb(5)),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          final check = await manager.checkForUpdate();

          expect(check.isFreshInstall, isFalse);
          expect(check.localVersion!.dbVersion, 5);
          expect(check.plan!.kind, LibraryUpdatePlanKind.none);
          expect(check.updateAvailable, isFalse);
          manager.dispose();
        });
      },
    );

    test(
      'אותה גרסה אבל release אחר, כש-ה-tag ידוע = פרסום מחדש של התוכן',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        await installExistingDb(5, appliedTag: 'v5');
        await writeMirror(
          tag: 'v5-fixed',
          compressedDb: compressWithZstd(bindings, buildRealDb(5)),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          final check = await manager.checkForUpdate();

          expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
          expect(check.plan!.fullDbReleaseTag, 'v5-fixed');
          manager.dispose();
        });
      },
    );

    test('אותו tag בדיוק = מעודכן', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        final check = await manager.checkForUpdate();
        expect(check.plan!.kind, LibraryUpdatePlanKind.none);
        manager.dispose();
      });
    });

    test('גרסה ישנה בלי מסלול דלתא נופלת להורדה מלאה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      await installExistingDb(4, appliedTag: 'v4');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        final check = await manager.checkForUpdate();

        expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
        expect(check.plan!.localVersion, 4);
        expect(check.plan!.targetVersion, 5);
        manager.dispose();
      });
    });

    // A locked live v26 must not read as "no version": that skipped the
    // no-downgrade guard and planned the mirror's older v21 full DB over it.
    test(
      'locked local DB fails the check instead of planning a downgrade',
      () async {
        final dbPath = await installExistingDb(26, appliedTag: 'v26');
        await writeMirror(
          tag: 'v21',
          compressedDb: Uint8List.fromList(const [1, 2, 3]),
        );

        await _withoutNetwork((_) async {
          final manager = LibraryManager(
            dataDir: dataDir,
            operatingSystem: 'linux',
            processGuard: const _NeverRunningGuard(),
            environment: hermeticEnvironment(),
            versionReader: const LocalDbVersionReader(
              busyTimeout: Duration(milliseconds: 50),
            ),
          );
          addTearDown(manager.dispose);
          // Unlocked, the guard holds: no plan installs the older v21.
          final unlocked = await manager.checkForUpdate();
          expect(
            unlocked.plan!.kind,
            isNot(LibraryUpdatePlanKind.fullDownload),
          );

          final writer = sqlite3.sqlite3.open(dbPath);
          try {
            writer.execute('BEGIN EXCLUSIVE');
            writer.execute(
              "UPDATE schema_meta SET value = '27' WHERE key = 'db_version'",
            );
            await expectLater(
              manager.checkForUpdate(),
              throwsA(
                isA<LocalDbUnreadableException>().having(
                  (e) => e.reason,
                  'reason',
                  LocalDbUnreadableReason.locked,
                ),
              ),
            );
          } finally {
            writer.execute('ROLLBACK');
            writer.close();
          }
        });
      },
    );

    test('מראה בלי נכס מסד כלל = blocked, לא קריסה', () async {
      await installExistingDb(4, appliedTag: 'v4');
      await writeMirror(tag: 'v9'); // release בלי seforim.db.zst

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        final check = await manager.checkForUpdate();
        // אין נכס להוריד ואין edges — אין מה לתכנן.
        expect(check.plan!.kind, LibraryUpdatePlanKind.none);
        manager.dispose();
      });
    });

    test('הורדה שנקטעה במראה מסומנת בתוצאת הבדיקה', () async {
      await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(
        tag: 'v5',
        compressedDb: Uint8List.fromList([1, 2, 3, 4]),
      );
      final archive = File(p.join(mirrorDir, 'assets', 'v5', 'seforim.db.zst'));
      final orphan = File(
        p.join(mirrorDir, 'assets', 'v6', 'seforim.db.zst.resume'),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        Future<bool> incomplete() async =>
            (await manager.checkForUpdate()).mirrorDownloadIncomplete;

        expect(await incomplete(), isFalse);

        await File('${archive.path}.resume').writeAsString('777\n"etag"');
        expect(await incomplete(), isFalse);

        await orphan.parent.create(recursive: true);
        await orphan.writeAsString('778\n"etag"');
        expect(await incomplete(), isTrue);

        await orphan.delete();
        await archive.writeAsBytes([1, 2, 3]);
        expect(await incomplete(), isTrue);

        await archive.delete();
        expect(await incomplete(), isTrue);
        manager.dispose();
      });
    });

    test('ערוץ pre-release: נספר רק כש-allowPrerelease פעיל', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      await installExistingDb(4, appliedTag: 'v4');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
        prerelease: true,
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        expect(
          (await manager.checkForUpdate()).plan!.kind,
          LibraryUpdatePlanKind.none,
        );

        // ההחלפה תופסת בבדיקה הבאה, בלי לבנות מנהל חדש.
        manager.allowPrerelease = true;
        expect(
          (await manager.checkForUpdate()).plan!.kind,
          LibraryUpdatePlanKind.fullDownload,
        );
        manager.dispose();
      });
    });

    // issue #249: אחרי שההחלה מוחקת patch פגום מהכונן, הבדיקה במחשב הלא-מקוון
    // חייבת לא לקרוס ולסמן שההורדה חסרה.
    test('patch שנמחק מהמראה: הבדיקה לא קורסת וההורדה מסומנת חסרה', () async {
      await installExistingDb(32, appliedTag: 'v32');
      final releases = <Map<String, dynamic>>[];
      Map<String, dynamic> asset(String tag, String name, String content) {
        final relative = p.join('assets', tag, name);
        final file = File(p.join(mirrorDir, relative));
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(content);
        return {
          'name': name,
          'downloadUrl': relative,
          'size': utf8.encode(content).length,
          'id': relative.hashCode.abs(),
        };
      }

      for (final (from, to) in [(31, 32), (32, 34), (34, 35), (35, 36)]) {
        final patch = 'patch-v$from-v$to.db.zst';
        final manifest = jsonEncode({
          'fromVersion': from,
          'toVersion': to,
          'fromSchemaVersion': 2,
          'toSchemaVersion': 2,
          'patchFormatVersion': 4,
          'fromContentHash': 'h$from',
          'toContentHash': 'h$to',
          'patchFiles': [
            {
              'file': patch,
              'compression': 'zstd',
              'sha256': 'a' * 64,
              'size': 5,
              'uncompressedSha256': 'b' * 64,
              'uncompressedSize': 9,
            },
          ],
        });
        releases.add({
          'tag': 'v$to',
          'isPrerelease': false,
          'isDraft': false,
          'assets': [
            asset('v$to', '$patch.manifest.json', manifest),
            asset('v$to', patch, 'patch'),
          ],
        });
      }
      await File(p.join(mirrorDir, 'releases.json')).writeAsString(
        jsonEncode({
          'formatVersion': 1,
          'exportedAt': DateTime.now().toIso8601String(),
          'releases': releases,
        }),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        expect(
          (await manager.checkForUpdate()).mirrorDownloadIncomplete,
          false,
        );

        File(
          p.join(mirrorDir, 'assets', 'v34', 'patch-v32-v34.db.zst'),
        ).deleteSync();
        final check = await manager.checkForUpdate();
        expect(check.mirrorDownloadIncomplete, isTrue);
        manager.dispose();
      });
    });
  });

  group('checkForUpdate — התאוששות משאריות קריסה', () {
    test('סכמה קריאה אינה מנקה סימון כשדף תוכן פגום', () async {
      final dbPath = await installExistingDb(5, appliedTag: 'v5');
      final db = sqlite3.sqlite3.open(dbPath);
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      db.execute("INSERT INTO source VALUES (1, 'content')");
      final source = db
          .select("SELECT rootpage FROM sqlite_master WHERE name = 'source'")
          .single;
      final rootPage = source['rootpage'] as int;
      final pageSize = db.select('PRAGMA page_size').single.values.first as int;
      db.close();
      final file = File(dbPath).openSync(mode: FileMode.append);
      try {
        file.setPositionSync((rootPage - 1) * pageSize);
        file.writeByteSync(0);
      } finally {
        file.closeSync();
      }
      expect(const LocalDbVersionReader().read(dbPath).dbVersion, 5);
      File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');
      await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        addTearDown(manager.dispose);
        final check = await manager.checkForUpdate();

        expect(check.localVersion!.hasVersionMeta, isFalse);
        expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
        expect(File('$dbPath.applying').existsSync(), isTrue);
      });
    });

    test('סימון עדכון שנקטע על DB תקין מנוקה והבדיקה ממשיכה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final dbPath = await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );
      // מסלול דלתא שנקטע: יש סימון, אין גיבוי — וה-DB עצמו תקין.
      File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        final check = await manager.checkForUpdate();

        expect(check.localVersion!.dbVersion, 5);
        expect(File('$dbPath.applying').existsSync(), isFalse);
        manager.dispose();
      });
    });

    test('בדיקת התקינות אחרי עדכון שנקטע מדווחת התחלה וסיום, ורק אז', () async {
      final dbPath = p.join(tempDir.path, 'books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);
      File(dbPath).writeAsStringSync('זה בכלל לא SQLite');
      await LibraryStateStore(
        p.join(dataDir, 'library_state.json'),
      ).saveCustomDbPath(dbPath);
      await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        addTearDown(manager.dispose);
        final events = <bool>[];
        manager.onPostCrashVerify = events.add;

        await manager.checkForUpdate();
        expect(events, isEmpty, reason: 'בלי סימון אין בדיקה ואין הודעה');

        File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');
        await manager.checkForUpdate();
        expect(events, [true, false]);
      });
    });

    test('סימון שנקטע על DB פגום מתוכנן כהורדה מלאה ולא נחסם', () async {
      final dbPath = p.join(tempDir.path, 'books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);
      File(dbPath).writeAsStringSync('זה בכלל לא SQLite');
      await LibraryStateStore(
        p.join(dataDir, 'library_state.json'),
      ).saveCustomDbPath(dbPath);
      File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');
      await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        final check = await manager.checkForUpdate();

        expect(check.isFreshInstall, isFalse);
        expect(check.dbPath, dbPath);
        expect(check.localVersion!.hasVersionMeta, isFalse);
        expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
        expect(
          check.plan!.reason,
          AppL10n.strings.libraryDomain.interruptedUpdateCorruptDb(
            AppL10n.strings.libraryDomain.interruptedUpdateFound,
          ),
        );
        expect(File('$dbPath.applying').existsSync(), isTrue);
        manager.dispose();
      });
    });

    test('נעילה בזמן בדיקת התקינות אינה מוצגת כמסד פגום', () async {
      final dbPath = await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));
      File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        addTearDown(manager.dispose);
        final writer = sqlite3.sqlite3.open(dbPath);
        try {
          writer.execute('BEGIN EXCLUSIVE');
          writer.execute(
            "UPDATE schema_meta SET value = '6' WHERE key = 'db_version'",
          );
          await expectLater(
            manager.checkForUpdate(),
            throwsA(
              isA<LocalDbUnreadableException>().having(
                (e) => e.reason,
                'reason',
                LocalDbUnreadableReason.locked,
              ),
            ),
          );
        } finally {
          writer.execute('ROLLBACK');
          writer.close();
        }
        expect(File('$dbPath.applying').existsSync(), isTrue);
      });
    });

    test('<db>.old יתום משוחזר גם כשהמסד לא ישב במיקום ההתקנה', () async {
      final home = p.join(tempDir.path, 'home');
      final exeDir = p.join(tempDir.path, 'portable-otzaria');
      await Directory(exeDir).create(recursive: true);
      File(
        p.join(exeDir, LibraryDbLocator.portableMarkerFileName),
      ).writeAsStringSync('');
      final livedAt = p.posix.join(
        home,
        '.local',
        'share',
        'otzaria',
        'books',
        LibraryDbLocator.databaseFileName,
      );
      await Directory(p.dirname(livedAt)).create(recursive: true);
      File('$livedAt.old').writeAsBytesSync(buildRealDb(5));
      await writeMirror(tag: 'v5');

      await _withoutNetwork((_) async {
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: {'HOME': home},
          otzariaLaunchPath: () async => p.posix.join(exeDir, 'otzaria'),
        );
        addTearDown(manager.dispose);
        expect(await manager.installDbPath(), isNot(livedAt));

        final check = await manager.checkForUpdate();

        expect(check.isFreshInstall, isFalse);
        expect(check.dbPath, livedAt);
        expect(check.localVersion!.dbVersion, 5);
        expect(File('$livedAt.old').existsSync(), isFalse);
      });
    });
  });

  group('checkForUpdate בזמן החלה', () {
    test(
      'אינו מריץ התאוששות מתחת להחלה חיה, ומריץ אותה אחרי שהסתיימה',
      () async {
        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        final dbBytes = buildRealDb(5);
        await writeMirror(tag: 'v5', compressedDb: Uint8List.fromList([1, 2]));
        final applier = _GatedApplier(dbBytes);

        await _withoutNetwork((_) async {
          final manager = LibraryManager(
            dataDir: dataDir,
            operatingSystem: 'linux',
            processGuard: const _NeverRunningGuard(),
            environment: hermeticEnvironment(),
            applier: applier,
          );
          final check = await manager.checkForUpdate();
          expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);

          final apply = manager.applyUpdate(check);
          await applier.staged.future;

          final midApply = await manager.checkForUpdate();
          expect(midApply.localVersion!.dbVersion, 4);
          expect(File('$dbPath.new').existsSync(), isTrue);
          expect(File('$dbPath.applying').existsSync(), isTrue);
          expect(File('$dbPath.download.zst').existsSync(), isTrue);

          applier.gate.complete();
          await apply;
          expect(File(dbPath).readAsBytesSync(), dbBytes);
          expect(File('$dbPath.new').existsSync(), isFalse);
          expect(File('$dbPath.applying').existsSync(), isFalse);
          expect(File('$dbPath.download.zst').existsSync(), isTrue);

          final after = await manager.checkForUpdate();
          expect(after.localVersion!.dbVersion, 5);
          expect(File('$dbPath.download.zst').existsSync(), isFalse);
          manager.dispose();
        });
      },
    );
  });

  group('applyUpdate', () {
    test(
      'סבב אופליין מלא: בדיקה → הורדה מלאה מהמראה → בדיקה חוזרת "מעודכן"',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        if (await const OtzariaProcessGuard().isAnyRunning(
          OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
        )) {
          markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
          return;
        }

        // ה-DB "החי" יושב בתיקייה זמנית ומוצבע דרך נתיב מותאם אישית: הבדיקה
        // לעולם לא נוגעת ב-seforim.db האמיתי של המפתח.
        await installExistingDb(4, appliedTag: 'v4');
        final dbBytes = buildRealDb(5);
        await writeMirror(
          tag: 'v5',
          compressedDb: compressWithZstd(bindings, dbBytes),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          final check = await manager.checkForUpdate();
          expect(check.plan!.kind, LibraryUpdatePlanKind.fullDownload);
          expect(check.plan!.localVersion, 4);

          final stages = <LibraryApplyStage>[];
          await manager.applyUpdate(
            check,
            onProgress: (progress) {
              if (stages.isEmpty || stages.last != progress.stage) {
                stages.add(progress.stage);
              }
            },
          );

          expect(stages.last, LibraryApplyStage.done);
          expect(File(check.dbPath!).readAsBytesSync(), dbBytes);

          // מה שנרשם ב-state הוא מה שמונע הצעת הורדה חוזרת בכל פתיחה.
          final store = LibraryStateStore(
            p.join(dataDir, 'library_state.json'),
          );
          expect((await store.loadAppliedRelease())?.tag, 'v5');
          expect(await store.loadCustomDbPath(), check.dbPath);

          final recheck = await manager.checkForUpdate();
          expect(recheck.isFreshInstall, isFalse);
          expect(recheck.plan!.kind, LibraryUpdatePlanKind.none);
          expect(recheck.updateAvailable, isFalse);
          manager.dispose();
        });
      },
    );

    test('"מה חדש" שבמראה לטווח שהוחל נמסר לאוצריא הניידת', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return;
      }
      await installExistingDb(4, appliedTag: 'v4');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );
      final changes = Directory(p.join(mirrorDir, 'changes'))
        ..createSync(recursive: true);
      for (final tag in ['v4-1', 'v5-1', 'v6-1']) {
        File(p.join(changes.path, '$tag.md')).writeAsStringSync('# $tag');
      }
      final exeDir = p.join(tempDir.path, 'portable-otzaria');
      Directory(exeDir).createSync(recursive: true);
      File(
        p.join(exeDir, LibraryDbLocator.portableMarkerFileName),
      ).writeAsStringSync('');

      await _withoutNetwork((_) async {
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: hermeticEnvironment(),
          otzariaLaunchPath: () async => p.posix.join(exeDir, 'otzaria'),
        );
        addTearDown(manager.dispose);
        final check = await manager.checkForUpdate();
        expect(
          (await manager.pendingChangesNotes(check)).map((n) => n.releaseTag),
          ['v5-1'],
        );

        final warnings = <Object>[];
        await manager.applyUpdate(check, onStateWarning: warnings.add);

        expect(warnings, isEmpty);
        final pending = Directory(
          p.join(exeDir, 'otzaria_data', 'pending_library_changes'),
        );
        expect(pending.listSync().map((e) => p.basename(e.path)), ['v5-1.md']);
        expect(
          File(p.join(pending.path, 'v5-1.md')).readAsStringSync(),
          '# v5-1',
        );
      });
    });

    // המראה שומרת בכוונה מסד מלא ישן מ-latest כשיש ממנו מסלול patches (ראו
    // `LibraryMirrorExporter._chooseFullDbCarrier`), ולכן ההשלמה רצה באותה
    // החלה — ומה שנרשם הוא הגרסה והתגית של סופה, לא של המסד שירד.
    test('הורדה מלאה + followUpDelta נרשמות לפי הגרסה הסופית', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return;
      }

      final dbPath = await installExistingDb(3, appliedTag: 'v3');
      final dbBytes = buildRealDb(5);
      final compressed = p.join(tempDir.path, 'old-full.db.zst');
      File(
        compressed,
      ).writeAsBytesSync(compressWithZstd(bindings, dbBytes), flush: true);

      final check = LibraryUpdateCheckResult(
        dbPath: dbPath,
        latestVersion: 6,
        latestContentTag: 'v6',
        plan: LibraryUpdatePlan.fullDownload(
          localVersion: 3,
          // היעד של ההורדה עצמה הוא מה שהנכס מביא — האימות שאחריה בודק אותו.
          targetVersion: 5,
          asset: ReleaseAsset(
            name: 'seforim.db.zst',
            downloadUrl: compressed,
            size: File(compressed).lengthSync(),
          ),
          releaseTag: 'v5',
          // שרשרת ריקה: כאן נבדק החיווט, לא החלת ה-patches עצמה (מכוסה
          // ב-library_update_applier_test).
          followUpDelta: LibraryUpdatePlan.delta(
            localVersion: 5,
            targetVersion: 6,
            steps: const [],
          ),
        ),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        await manager.applyUpdate(check);

        expect(File(dbPath).readAsBytesSync(), dbBytes);
        final store = LibraryStateStore(p.join(dataDir, 'library_state.json'));
        // 'v5' כאן היה מסמן את המראה כ"תוכן אחר" ומציע 1GB בכל פתיחה.
        expect((await store.loadAppliedRelease())?.tag, 'v6');
        final notice = await manager.pendingReindexRequest(dbPath: dbPath);
        expect(notice!.dbVersion, 6);
        manager.dispose();
      });
    });

    test('הורדה מלאה בלי השלמה נרשמת לפי ה-release של המסד המלא', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return;
      }

      final dbPath = await installExistingDb(4, appliedTag: 'v4');
      final dbBytes = buildRealDb(5);
      final compressed = p.join(tempDir.path, 'full-5a.db.zst');
      File(
        compressed,
      ).writeAsBytesSync(compressWithZstd(bindings, dbBytes), flush: true);

      final check = LibraryUpdateCheckResult(
        dbPath: dbPath,
        latestVersion: 5,
        latestContentTag: 'v5-b',
        plan: LibraryUpdatePlan.fullDownload(
          localVersion: 4,
          targetVersion: 5,
          asset: ReleaseAsset(
            name: 'seforim.db.zst',
            downloadUrl: compressed,
            size: File(compressed).lengthSync(),
          ),
          releaseTag: 'v5-a',
        ),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();
        await manager.applyUpdate(check);

        final applied = await LibraryStateStore(
          p.join(dataDir, 'library_state.json'),
        ).loadAppliedRelease();
        expect(applied?.tag, 'v5-a');
        expect(applied?.dbVersion, 5);
        manager.dispose();
      });
    });

    group('עדכון שאוצריא ביצעה בעצמה', () {
      Future<int?> record(
        LibraryManager manager,
        String dbPath, {
        int latestVersion = 5,
      }) => manager.recordExternalDbUpdate(
        dbPath: dbPath,
        fromVersion: 4,
        latestVersion: latestVersion,
        latestContentTag: 'v5-b',
      );

      test('נרשמים הגרסה שנקראה מהמסד והתוכן — בלי סימון לאינדקס', () async {
        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        File(dbPath).writeAsBytesSync(buildRealDb(5), flush: true);
        final manager = hermeticManager();

        final version = await record(manager, dbPath);

        final store = LibraryStateStore(p.join(dataDir, 'library_state.json'));
        final applied = await store.loadAppliedRelease();
        expect(version, 5);
        expect(applied?.tag, 'v5-b');
        expect(applied?.dbVersion, 5);
        expect((await store.loadKnownDbVersions()).values, contains(5));
        expect(await manager.pendingReindexRequest(dbPath: dbPath), isNull);
        manager.dispose();
      });

      test('גרסה שאינה החדשה במראה — בלי tag: לא ידוע מאיזה release', () async {
        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        File(dbPath).writeAsBytesSync(buildRealDb(5), flush: true);
        final manager = hermeticManager();

        final version = await record(manager, dbPath, latestVersion: 6);

        final store = LibraryStateStore(p.join(dataDir, 'library_state.json'));
        expect(version, 5);
        expect((await store.loadAppliedRelease())?.tag, 'v4');
        expect((await store.loadKnownDbVersions()).values, contains(5));
        manager.dispose();
      });

      test('"מה חדש" של הגרסאות שהוחלו נמסר לאוצריא', () async {
        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        File(dbPath).writeAsBytesSync(buildRealDb(5), flush: true);
        final manager = hermeticManager();
        final notes = Directory(
          LibraryChangesNotes.mirrorFolder(manager.mirrorDir),
        )..createSync(recursive: true);
        File(p.join(notes.path, 'v5-b.md')).writeAsStringSync('# חדש');
        final root = OtzariaDataRoot.resolve(
          null,
          operatingSystem: 'linux',
          environment: hermeticEnvironment(),
        )!;
        Directory(root).createSync(recursive: true);

        await record(manager, dbPath);

        expect(
          File(
            p.join(root, LibraryChangesNotes.pendingFolderName, 'v5-b.md'),
          ).readAsStringSync(),
          '# חדש',
        );
        manager.dispose();
      });

      test('קריאת מסד שנכשלה (אוצריא עוד כותבת) — אזהרה, לא חריג', () async {
        final warnings = <Object>[];
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: hermeticEnvironment(),
          versionReader: const _ThrowingVersionReader(),
        );
        addTearDown(manager.dispose);

        final version = await manager.recordExternalDbUpdate(
          dbPath: p.join(dataDir, 'seforim.db'),
          fromVersion: 4,
          latestVersion: 5,
          latestContentTag: 'v5-b',
          onStateWarning: warnings.add,
        );

        expect(version, isNull);
        expect(warnings.single, isA<StateError>());
      });

      test('מסד שלא התקדם אינו נרשם כמעודכן', () async {
        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        final manager = hermeticManager();

        final version = await record(manager, dbPath);

        final applied = await LibraryStateStore(
          p.join(dataDir, 'library_state.json'),
        ).loadAppliedRelease();
        expect(version, 4);
        expect(applied?.tag, 'v4');
        manager.dispose();
      });
    });

    // v26 של SeforimLibrary פורסמה עם patches בסכמה שהמחיל אינו יודע להחיל:
    // המסד המלא הישן הותקן, הצעד הראשון בשרשרת ההשלמה הצליח והשני נדחה.
    // הרישום חייב להיות הגרסה שהמסד באמת הגיע אליה ולא זו של המסד המלא —
    // אחרת ה-state מצהיר על גרסה אחת בעוד המסד בגרסה אחרת.
    test(
      'שרשרת השלמה שנקטעה נרשמת לפי הצעד שהצליח, לא לפי המסד המלא',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        if (await const OtzariaProcessGuard().isAnyRunning(
          OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
        )) {
          markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
          return;
        }

        // המסד החי מתקדם מהמסד המלא שבמראה — בדיוק המצב שבו הבאג התגלה.
        final dbPath = await installExistingDb(23, appliedTag: 'v23');
        final compressed = p.join(tempDir.path, 'full-21.db.zst');
        File(compressed).writeAsBytesSync(
          compressWithZstd(
            bindings,
            buildPatchableDb(21, [
              [1, 'aleph'],
            ]),
          ),
          flush: true,
        );

        final check = LibraryUpdateCheckResult(
          dbPath: dbPath,
          latestVersion: 26,
          latestContentTag: 'v26',
          plan: LibraryUpdatePlan.fullDownload(
            localVersion: 23,
            targetVersion: 21,
            asset: ReleaseAsset(
              name: 'seforim.db.zst',
              downloadUrl: compressed,
              size: File(compressed).lengthSync(),
            ),
            releaseTag: 'v21',
            followUpDelta: LibraryUpdatePlan.delta(
              localVersion: 21,
              targetVersion: 26,
              steps: [
                buildPatchEdge(
                  from: 21,
                  to: 22,
                  upsertRows: [
                    [2, 'bet'],
                  ],
                ),
                buildPatchEdge(
                  from: 22,
                  to: 26,
                  upsertRows: [
                    [3, 'gimel'],
                  ],
                  toSchemaVersion: kSupportedDbSchemaVersion + 1,
                ),
              ],
            ),
          ),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          await expectLater(
            manager.applyUpdate(check),
            throwsA(isA<PatchApplyException>()),
          );

          // המסד נעצר ב-22, וזו הגרסה שנרשמה — 21 כאן היה שקר על הדיסק.
          expect(const LocalDbVersionReader().read(dbPath).dbVersion, 22);
          final store = LibraryStateStore(
            p.join(dataDir, 'library_state.json'),
          );
          expect((await store.loadAppliedRelease())?.dbVersion, 22);
          expect(
            (await manager.pendingReindexRequest(dbPath: dbPath))?.dbVersion,
            22,
          );
          manager.dispose();
        });
      },
    );

    test('תוכנית none / חסרה — לא עושה כלום', () async {
      final manager = hermeticManager();
      final dbPath = p.join(tempDir.path, 'books', 'seforim.db');

      await manager.applyUpdate(LibraryUpdateCheckResult(dbPath: dbPath));
      await manager.applyUpdate(
        LibraryUpdateCheckResult(
          dbPath: dbPath,
          plan: LibraryUpdatePlan.none(localVersion: 5),
        ),
      );
      await manager.applyUpdate(
        LibraryUpdateCheckResult(
          dbPath: null,
          plan: LibraryUpdatePlan.fullDownload(
            localVersion: 0,
            asset: const ReleaseAsset(
              name: 'seforim.db.zst',
              downloadUrl: 'nowhere.zst',
              size: 1,
            ),
            releaseTag: 'v5',
          ),
        ),
      );

      expect(File(dbPath).existsSync(), isFalse);
      expect(
        await LibraryStateStore(
          p.join(dataDir, 'library_state.json'),
        ).loadAppliedRelease(),
        isNull,
      );
      manager.dispose();
    });

    // ההתאוששות מ-issue #19: מסלול דלתא שנכשל (patch שאינו מתאים למסד) אינו
    // מותיר את המשתמש תקוע — אותה בדיקה מותקנת דרך המסד המלא שבמראה.
    test(
      'useFullDownloadFallback מתקין את המסד המלא במקום ה-patches',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        if (await const OtzariaProcessGuard().isAnyRunning(
          OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
        )) {
          markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
          return;
        }

        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        final dbBytes = buildRealDb(5);
        final compressed = p.join(tempDir.path, 'full.db.zst');
        File(
          compressed,
        ).writeAsBytesSync(compressWithZstd(bindings, dbBytes), flush: true);

        final check = LibraryUpdateCheckResult(
          dbPath: dbPath,
          latestVersion: 5,
          latestContentTag: 'v5',
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 5,
            steps: const [],
            fullDownloadFallback: LibraryUpdatePlan.fullDownload(
              localVersion: 4,
              targetVersion: 5,
              asset: ReleaseAsset(
                name: 'seforim.db.zst',
                downloadUrl: compressed,
                size: File(compressed).lengthSync(),
              ),
              releaseTag: 'v5',
            ),
          ),
        );
        expect(check.canFallBackToFullDownload, isTrue);

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          await manager.applyUpdate(check, useFullDownloadFallback: true);

          expect(File(dbPath).readAsBytesSync(), dbBytes);
          expect(
            (await LibraryStateStore(
              p.join(dataDir, 'library_state.json'),
            ).loadAppliedRelease())?.tag,
            'v5',
          );
          manager.dispose();
        });
      },
    );

    test(
      'מסלול חלופי שנוחת מתחת ל-latest נרשם עם ה-tag של המסד המלא',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        if (await const OtzariaProcessGuard().isAnyRunning(
          OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
        )) {
          markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
          return;
        }

        final dbPath = await installExistingDb(4, appliedTag: 'v4');
        final dbBytes = buildRealDb(5);
        final compressed = p.join(tempDir.path, 'full-below-latest.db.zst');
        File(
          compressed,
        ).writeAsBytesSync(compressWithZstd(bindings, dbBytes), flush: true);

        final check = LibraryUpdateCheckResult(
          dbPath: dbPath,
          latestVersion: 6,
          latestContentTag: 'v6',
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 6,
            steps: const [],
            fullDownloadFallback: LibraryUpdatePlan.fullDownload(
              localVersion: 4,
              targetVersion: 5,
              asset: ReleaseAsset(
                name: 'seforim.db.zst',
                downloadUrl: compressed,
                size: File(compressed).lengthSync(),
              ),
              releaseTag: 'v5',
            ),
          ),
        );

        await _withoutNetwork((_) async {
          final manager = hermeticManager();
          await manager.applyUpdate(check, useFullDownloadFallback: true);

          final applied = await LibraryStateStore(
            p.join(dataDir, 'library_state.json'),
          ).loadAppliedRelease();
          expect(applied?.tag, 'v5');
          expect(applied?.dbVersion, 5);
          manager.dispose();
        });
      },
    );

    test('בקשת מסלול חלופי שאינו קיים נכשלת במקום לא לעשות כלום', () async {
      final manager = hermeticManager();

      await expectLater(
        manager.applyUpdate(
          LibraryUpdateCheckResult(
            dbPath: p.join(tempDir.path, 'seforim.db'),
            plan: LibraryUpdatePlan.delta(
              localVersion: 4,
              targetVersion: 5,
              steps: const [],
            ),
          ),
          useFullDownloadFallback: true,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.fullDbAssetMissingFromPlan,
          ),
        ),
      );
      manager.dispose();
    });

    test('תוכנית blocked זורקת LibraryApplyException עם הסיבה', () async {
      final manager = hermeticManager();

      await expectLater(
        manager.applyUpdate(
          LibraryUpdateCheckResult(
            dbPath: p.join(tempDir.path, 'seforim.db'),
            plan: LibraryUpdatePlan.blocked(
              localVersion: 4,
              targetVersion: 9,
              reason: 'אין מסלול',
            ),
          ),
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            'אין מסלול',
          ),
        ),
      );
      manager.dispose();
    });
  });

  group('קופסת ההגדרות של אוצריא נקראת פעם אחת בכל בדיקה', () {
    test('התקנה טרייה', () async {
      await writeMirror(tag: 'v5');
      final reader = _CountingSettingsReader();

      await _withoutNetwork((_) async {
        final manager = hermeticManager(settingsReader: reader);
        addTearDown(manager.dispose);
        expect((await manager.checkForUpdate()).isFreshInstall, isTrue);
      });

      expect(reader.reads, isNotEmpty);
      expect(reader.reads.values, everyElement(1));
    });

    test('מסד קיים', () async {
      await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(tag: 'v5');
      final reader = _CountingSettingsReader();

      await _withoutNetwork((_) async {
        final manager = hermeticManager(settingsReader: reader);
        addTearDown(manager.dispose);
        expect((await manager.checkForUpdate()).isFreshInstall, isFalse);
      });

      expect(reader.reads, isNotEmpty);
      expect(reader.reads.values, everyElement(1));
    });

    test('סיום התקנה טרייה ב-applyUpdate', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return;
      }
      final dbPath = p.join(tempDir.path, 'fresh-books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);
      final check = freshCheck(dbPath);
      final reader = _CountingSettingsReader();
      final settingsRoot = p.posix.join(
        hermeticEnvironment()['HOME']!,
        '.local',
        'share',
        'otzaria',
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager(settingsReader: reader);
        addTearDown(manager.dispose);
        final notSet = <String>[];
        await manager.applyUpdate(check, onLibraryLocationNotSet: notSet.add);
        expect(notSet, [dbPath]);
      });

      expect(await File(dbPath).exists(), isTrue);
      expect(reader.reads, {settingsRoot: 1});
    });

    test('החיפוש החכם ב-applyUpdate', () async {
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return;
      }
      final dbPath = await installExistingDb(5, appliedTag: 'v5');
      final reader = _CountingSettingsReader(
        settings: const OtzariaSettings(
          searchFeedbackConsent: 'granted',
          searchFeedbackConsentVersion: 1,
        ),
      );
      final warnings = <String>[];

      await _withoutNetwork((_) async {
        final manager = hermeticManager(settingsReader: reader);
        addTearDown(manager.dispose);
        await manager.applyUpdate(
          LibraryUpdateCheckResult(
            dbPath: dbPath,
            semanticPending: true,
            semanticConsentGranted: true,
          ),
          onCompanionWarning: (_, error) => warnings.add('$error'),
        );
      });

      expect(
        warnings,
        isNot(
          anyElement(
            contains(AppL10n.strings.libraryDomain.semanticConsentRequired),
          ),
        ),
      );
      expect(reader.reads, isNotEmpty);
      expect(reader.reads.values, everyElement(1));
    });
  });

  group('mirrorReadOnly reaches the applier', () {
    for (final readOnly in [true, false]) {
      test(
        'a full-download asset failing sha256 is '
        '${readOnly ? 'kept' : 'deleted'} with mirrorReadOnly: $readOnly',
        () async {
          if (bindings == null) {
            markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
            return;
          }
          await installExistingDb(5, appliedTag: 'v5');
          await writeMirror(
            tag: 'v6',
            compressedDb: compressWithZstd(bindings, buildRealDb(6)),
          );
          final manifest = File(p.join(mirrorDir, 'releases.json'));
          final json = jsonDecode(await manifest.readAsString()) as Map;
          final assets = ((json['releases'] as List).single as Map)['assets'];
          (assets as List).single['digest'] = 'sha256:${'a' * 64}';
          await manifest.writeAsString(jsonEncode(json));
          final asset = File(
            p.join(mirrorDir, 'assets', 'v6', 'seforim.db.zst'),
          );

          await _withoutNetwork((_) async {
            final manager = LibraryManager(
              dataDir: dataDir,
              operatingSystem: 'linux',
              processGuard: const _NeverRunningGuard(),
              environment: hermeticEnvironment(),
              mirrorReadOnly: readOnly,
            );
            addTearDown(manager.dispose);
            final check = await manager.checkForUpdate();
            expect(check.dbUpdateAvailable, isTrue);
            await expectLater(manager.applyUpdate(check), throwsA(anything));
          });

          expect(asset.existsSync(), readOnly);
        },
      );
    }
  });

  group('smart-search on an unchanged local library', () {
    test(
      'a downgraded app cannot report a matching installed set as all clear',
      () async {
        await writeCatalogBundle(supported: false);
        final db = await installExistingDb(30, appliedTag: 'v30');
        await writeMirror(tag: 'v30', compressedDb: Uint8List.fromList([1]));
        await installModels(p.dirname(db));
        await writeInstalledSet(p.join(tempDir.path, 'vectors'), version: 30);
        final github = FakeVectorsGithub()..base(30);
        addTearDown(github.client.close);
        final online = SemanticSearchAssets(httpClient: github.client);
        addTearDown(online.dispose);
        await online.sync(
          mirrorDir: p.join(dataDir, 'mirror', 'semantic'),
          libraryTag: libraryTagOf(30),
        );
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          environment: hermeticEnvironment(),
          processGuard: const _NeverRunningGuard(),
          settingsReader: _CountingSettingsReader(
            settings: const OtzariaSettings(
              searchFeedbackConsent: 'granted',
              searchFeedbackConsentVersion: 1,
              semanticModelQuantization: 'int8',
              semanticDataEnabled: true,
            ),
          ),
          otzariaAppVersion: () async => '0.9.98.2',
          otzariaLaunchPath: () async => catalogExecutable(),
        );
        addTearDown(manager.dispose);
        await _withoutNetwork((_) async {
          final check = await manager.checkForUpdate();
          expect(check.semanticAllClear, isFalse);
          expect(check.semanticStatus?.state, SmartSearchState.unsupported);
          expect(
            check.semanticStatus?.present,
            containsAll(SmartSearchPart.values),
          );
          expect(
            check.semanticIncompatibility?.reason,
            SemanticIncompatibilityReason.updateOtzaria,
          );
        });
      },
    );

    for (final mirroredVersion in [0, 29, 30]) {
      test('uses local v30 with a v$mirroredVersion library mirror', () async {
        await writeCatalogBundle();
        await installExistingDb(30, appliedTag: 'v30');
        await writeMirror(
          tag: 'v$mirroredVersion',
          compressedDb: Uint8List.fromList([1]),
        );
        final github = FakeVectorsGithub()..base(30);
        addTearDown(github.client.close);
        final online = SemanticSearchAssets(httpClient: github.client);
        addTearDown(online.dispose);
        await online.sync(
          mirrorDir: p.join(dataDir, 'mirror', 'semantic'),
          libraryTag: libraryTagOf(30),
        );

        await _withoutNetwork((_) async {
          final manager = LibraryManager(
            dataDir: dataDir,
            operatingSystem: 'linux',
            processGuard: const _NeverRunningGuard(),
            environment: hermeticEnvironment(),
            settingsReader: _CountingSettingsReader(
              settings: const OtzariaSettings(
                searchFeedbackConsent: 'granted',
                searchFeedbackConsentVersion: 1,
              ),
            ),
            otzariaAppVersion: () async => '0.9.98.2',
            otzariaLaunchPath: () async => catalogExecutable(),
            semanticAssetsFactory: (_) => SemanticSearchAssets(),
          );
          addTearDown(manager.dispose);
          final check = await manager.checkForUpdate();
          expect(check.plan?.kind, LibraryUpdatePlanKind.none);
          expect(check.semanticPending, isTrue);
          expect(check.semanticIncompatibility, isNull);
        });
      });
    }
  });

  group('an Otzaria that installs keyed vectors by itself', () {
    /// Its vectors on the drive, beside (or without) today's set.
    Future<LibraryUpdateCheckResult> checkWith({
      required bool keyedApp,
      required bool segmentsOnDrive,
    }) async {
      await writeCatalogBundle(keyed: keyedApp);
      await installExistingDb(30, appliedTag: 'v30');
      await writeMirror(tag: 'v30', compressedDb: Uint8List.fromList([1]));
      if (segmentsOnDrive) {
        final github = FakeVectorsGithub()..base(30);
        addTearDown(github.client.close);
        final online = SemanticSearchAssets(httpClient: github.client);
        addTearDown(online.dispose);
        await online.sync(
          mirrorDir: p.join(dataDir, 'mirror', 'semantic'),
          libraryTag: libraryTagOf(30),
        );
      }
      final record = File(
        p.join(
          dataDir,
          'mirror',
          KeyedMirrorRecord.folderName,
          KeyedMirrorRecord.fileName,
        ),
      );
      await record.create(recursive: true);
      await record.writeAsString(
        jsonEncode(
          const KeyedMirrorRecord(
            apps: {'1.0.0': 'https://example.com/catalog.json'},
            files: [],
            releases: [],
          ).toJson(),
        ),
      );
      late LibraryUpdateCheckResult result;
      await _withoutNetwork((_) async {
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: hermeticEnvironment(),
          settingsReader: _CountingSettingsReader(
            settings: const OtzariaSettings(
              searchFeedbackConsent: 'granted',
              searchFeedbackConsentVersion: 1,
              semanticDataEnabled: true,
            ),
          ),
          otzariaAppVersion: () async => '0.9.98.2',
          otzariaLaunchPath: () async => catalogExecutable(),
          semanticAssetsFactory: (_) => SemanticSearchAssets(),
        );
        addTearDown(manager.dispose);
        result = await manager.checkForUpdate();
      });
      return result;
    }

    test('is offered no segment vectors, even with a set for them', () async {
      final result = await checkWith(keyedApp: true, segmentsOnDrive: true);
      expect(result.semanticState, SmartSearchState.notInUse);
      expect(result.semanticPending, isFalse);
      expect(result.semanticIncompatibility, isNull);
    });

    test(
      'a drive with its vectors alone asks today\'s Otzaria to update',
      () async {
        final result = await checkWith(keyedApp: false, segmentsOnDrive: false);
        expect(result.semanticState, SmartSearchState.unsupported);
        expect(result.semanticPending, isFalse);
        expect(
          result.semanticIncompatibility?.reason,
          SemanticIncompatibilityReason.updateOtzaria,
        );
      },
    );

    test('today\'s set on the same drive still installs', () async {
      final result = await checkWith(keyedApp: false, segmentsOnDrive: true);
      expect(result.semanticPending, isTrue);
      expect(result.semanticIncompatibility, isNull);
    });
  });

  group('an Otzaria that updates smart search from the drive itself', () {
    // $HOME/.local/share/otzaria is the data root of catalogExecutable().
    const declaring = {'appVersion': '0.9.98.2', 'semanticFromMirror': 1};

    Future<LibraryUpdateCheckResult> checkAs({
      Map<String, Object?>? capabilities = declaring,
      String installed = '0.9.98.2',
      int? setVersion = 29,
      bool consent = true,
      String? exePath,
    }) async {
      await writeCatalogBundle();
      final db = await installExistingDb(30, appliedTag: 'v30');
      await writeMirror(tag: 'v30', compressedDb: Uint8List.fromList([1]));
      final github = FakeVectorsGithub()..base(30);
      addTearDown(github.client.close);
      final online = SemanticSearchAssets(httpClient: github.client);
      addTearDown(online.dispose);
      await online.sync(
        mirrorDir: p.join(dataDir, 'mirror', 'semantic'),
        libraryTag: libraryTagOf(30),
      );
      await installModels(p.dirname(db));
      if (setVersion != null) {
        await writeInstalledSet(
          p.join(tempDir.path, 'vectors'),
          version: setVersion,
        );
      }
      if (capabilities != null) {
        final file = File(
          p.join(
            hermeticEnvironment()['HOME']!,
            '.local',
            'share',
            'otzaria',
            OtzariaCapabilities.fileName,
          ),
        );
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({
            'exePath': exePath ?? catalogExecutable(),
            ...capabilities,
          }),
        );
      }
      late LibraryUpdateCheckResult result;
      await _withoutNetwork((_) async {
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: hermeticEnvironment(),
          settingsReader: _CountingSettingsReader(
            settings: OtzariaSettings(
              searchFeedbackConsent: consent ? 'granted' : null,
              searchFeedbackConsentVersion: consent ? 1 : null,
              semanticDataEnabled: true,
            ),
          ),
          otzariaAppVersion: () async => installed,
          otzariaLaunchPath: () async => catalogExecutable(),
          semanticAssetsFactory: (_) => SemanticSearchAssets(),
        );
        addTearDown(manager.dispose);
        result = await manager.checkForUpdate();
      });
      return result;
    }

    test('an older installed set is left to it', () async {
      final result = await checkAs();
      expect(result.semanticState, SmartSearchState.readyOnDrive);
      expect(result.semanticPending, isTrue);
      expect(result.semanticStatus?.otzariaCanUpdate, isTrue);
      expect(result.semanticByOtzaria, isTrue);
    });

    test('without the capability the launcher installs, as before', () async {
      final result = await checkAs(capabilities: {'appVersion': '0.9.98.2'});
      expect(result.semanticPending, isTrue);
      expect(result.semanticStatus?.otzariaCanUpdate, isTrue);
      expect(result.semanticByOtzaria, isFalse);
    });

    test('no capabilities file at all: the launcher installs', () async {
      final result = await checkAs(capabilities: null);
      expect(result.semanticPending, isTrue);
      expect(result.semanticByOtzaria, isFalse);
    });

    test('a first install stays the launcher\'s', () async {
      final result = await checkAs(setVersion: null);
      expect(result.semanticPending, isTrue);
      expect(result.semanticStatus?.otzariaCanUpdate, isFalse);
      expect(result.semanticByOtzaria, isFalse);
    });

    test('an older app\'s file does not speak for the installed one', () async {
      final result = await checkAs(
        installed: '0.9.99',
        capabilities: {...declaring, 'appVersion': '0.9.98.2'},
      );
      expect(result.semanticByOtzaria, isFalse);
    });

    test(
      'a file written for another exe does not speak for this one',
      () async {
        final result = await checkAs(exePath: '/elsewhere/otzaria');
        expect(result.semanticByOtzaria, isFalse);
      },
    );

    test(
      'without consent Otzaria does not update, so neither is it left to it',
      () async {
        final result = await checkAs(consent: false);
        expect(result.semanticByOtzaria, isFalse);
      },
    );

    test('nothing pending: nothing to leave to it', () async {
      final result = await checkAs(setVersion: 30);
      expect(result.semanticState, SmartSearchState.installedVerified);
      expect(result.semanticByOtzaria, isFalse);
    });
  });

  group('old smart-search leftovers', () {
    late String semanticDir;
    late File leftover;
    late Directory oldModel;

    setUp(() async {
      semanticDir = p.join(dataDir, 'mirror', 'semantic');
      leftover = File(p.join(semanticDir, 'semantic-incompatible.json'));
      oldModel = Directory(
        p.join(semanticDir, libraryTagOf(30), 'meivin-round2-onnx'),
      );
      await installExistingDb(30, appliedTag: 'v30');
      await writeMirror(tag: 'v30', compressedDb: Uint8List.fromList([1]));
      await writeCatalogBundle();
    });

    LibraryManager newManager({bool readOnly = false}) {
      final manager = LibraryManager(
        dataDir: dataDir,
        mirrorReadOnly: readOnly,
        operatingSystem: 'linux',
        processGuard: const _NeverRunningGuard(),
        environment: hermeticEnvironment(),
        settingsReader: _CountingSettingsReader(
          settings: const OtzariaSettings(
            searchFeedbackConsent: 'granted',
            searchFeedbackConsentVersion: 1,
          ),
        ),
        otzariaAppVersion: () async => '0.9.98.2',
        otzariaLaunchPath: () async => catalogExecutable(),
        semanticAssetsFactory: (_) => SemanticSearchAssets(),
      );
      addTearDown(manager.dispose);
      return manager;
    }

    Future<LibraryUpdateCheckResult> check(LibraryManager manager) async {
      late LibraryUpdateCheckResult result;
      await _withoutNetwork(
        (_) async => result = await manager.checkForUpdate(),
      );
      return result;
    }

    Future<void> fillDrive() async {
      final github = FakeVectorsGithub()..base(30);
      addTearDown(github.client.close);
      final online = SemanticSearchAssets(httpClient: github.client);
      addTearDown(online.dispose);
      await online.sync(mirrorDir: semanticDir, libraryTag: libraryTagOf(30));
    }

    Future<void> plantLeftover() async {
      await leftover.parent.create(recursive: true);
      await leftover.writeAsString(
        jsonEncode({
          'engine': {'lineTextVersion': 4, 'keyVersion': 1},
          'releases': {
            'vectors-${libraryTagOf(30)}': {
              'key': 'k',
              'lineTextVersion': 3,
              'keyVersion': 1,
            },
          },
        }),
      );
      await File(p.join(oldModel.path, 'model.json')).create(recursive: true);
    }

    test(
      'are removed once, when the drive holds the catalogue model',
      () async {
        await fillDrive();
        final manager = newManager();
        await plantLeftover();

        final result = await check(manager);
        expect(result.semanticStatus?.state, SmartSearchState.readyOnDrive);
        expect(leftover.existsSync(), isFalse);
        expect(oldModel.existsSync(), isFalse);

        await plantLeftover();
        await check(manager);
        expect(leftover.existsSync(), isTrue, reason: 'one pass per manager');
      },
    );

    test('stay while the drive holds nothing of the catalogue model', () async {
      await storeCatalog(semanticDir);
      final manager = newManager();
      await plantLeftover();

      final result = await check(manager);

      expect(
        result.semanticStatus?.state,
        isNot(SmartSearchState.readyOnDrive),
      );
      expect(leftover.existsSync(), isTrue);
      expect(oldModel.existsSync(), isTrue);
    });

    test('stay when a refreshed catalogue never got its sync', () async {
      await fillDrive();
      await storeCatalog(semanticDir, model: FixtureModel('b'), revision: 2);
      final manager = newManager();
      await plantLeftover();

      final result = await check(manager);

      expect(result.semanticStatus?.state, SmartSearchState.driveNotMatching);
      expect(leftover.existsSync(), isTrue);
      expect(oldModel.existsSync(), isTrue);
    });

    test('are left alone on a read-only mirror', () async {
      await fillDrive();
      await plantLeftover();
      final manager = newManager(readOnly: true);

      await check(manager);
      await check(manager);

      expect(leftover.existsSync(), isTrue);
      expect(oldModel.existsSync(), isTrue);
    });

    test('a link inside the mirror is never followed', () async {
      await fillDrive();
      await plantLeftover();
      final outside = File(p.join(tempDir.path, 'outside', 'precious.txt'))
        ..createSync(recursive: true);
      try {
        Link(p.join(oldModel.path, 'link')).createSync(outside.parent.path);
      } on FileSystemException {
        markTestSkipped('symbolic links are not available here');
        return;
      }

      await check(newManager());

      expect(outside.existsSync(), isTrue);
      expect(
        oldModel.existsSync(),
        isTrue,
        reason: 'kept whole, with its link',
      );
    });
  });

  group('smart-search install against the target Otzaria', () {
    void guardedTest(String name, Future<void> Function() body) =>
        test(name, () async {
          if (await const OtzariaProcessGuard().isAnyRunning(
            OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
          )) {
            markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
            return;
          }
          await body();
        });
    Future<({List<Object> warnings, FakeVectorsEngine engine, String vectors})>
    applyWith({
      String? installed,
      String? launchPath,
      String? capabilitiesJson,
      bool catalogSupport = true,
    }) async {
      await writeCatalogBundle(supported: catalogSupport);
      final dbPath = await installExistingDb(30, appliedTag: 'v30');
      final github = FakeVectorsGithub()..base(30);
      addTearDown(github.client.close);
      final online = SemanticSearchAssets(httpClient: github.client);
      addTearDown(online.dispose);
      await online.sync(
        mirrorDir: p.join(dataDir, 'mirror', 'semantic'),
        libraryTag: libraryTagOf(30),
      );
      if (capabilitiesJson != null) {
        final capabilities = File(
          p.join(
            hermeticEnvironment()['HOME']!,
            '.local',
            'share',
            'otzaria',
            OtzariaCapabilities.fileName,
          ),
        );
        await capabilities.parent.create(recursive: true);
        await capabilities.writeAsString(capabilitiesJson);
      }
      final vectors = p.join(tempDir.path, 'vectors');
      final engine = FakeVectorsEngine(present: false);
      final warnings = <Object>[];
      await _withoutNetwork((_) async {
        final manager = LibraryManager(
          dataDir: dataDir,
          operatingSystem: 'linux',
          processGuard: const _NeverRunningGuard(),
          environment: hermeticEnvironment(),
          settingsReader: _CountingSettingsReader(
            settings: const OtzariaSettings(
              searchFeedbackConsent: 'granted',
              searchFeedbackConsentVersion: 1,
            ),
          ),
          otzariaAppVersion: () async => installed,
          otzariaLaunchPath: () async => launchPath ?? catalogExecutable(),
          semanticAssetsFactory: (_) =>
              SemanticSearchAssets(engineFactory: (_) async => engine),
        );
        addTearDown(manager.dispose);
        await manager.applyUpdate(
          LibraryUpdateCheckResult(
            dbPath: dbPath,
            semanticPending: true,
            semanticConsentGranted: true,
          ),
          onCompanionWarning: (_, error) => warnings.add(error),
        );
      });
      return (warnings: warnings, engine: engine, vectors: vectors);
    }

    Matcher blockedAs(SemanticIncompatibilityReason reason) =>
        isA<SemanticEngineIncompatibleException>().having(
          (e) => e.reason,
          'reason',
          reason,
        );

    void expectBlocked(
      ({List<Object> warnings, FakeVectorsEngine engine, String vectors}) run,
      SemanticIncompatibilityReason reason,
    ) {
      expect(run.warnings, [blockedAs(reason)]);
      expect(run.engine.installs, isEmpty);
      expect(File(p.join(run.vectors, 'CURRENT')).existsSync(), isFalse);
    }

    guardedTest('a catalogue-capable bundle and current engine install without '
        'a capabilities file', () async {
      final run = await applyWith(installed: '0.9.98.2');
      expect(run.engine.installs, hasLength(1));
      expect(
        run.warnings.whereType<SemanticEngineIncompatibleException>(),
        isEmpty,
      );
    });

    guardedTest(
      'text-4 alone cannot prove catalogue support after a downgrade',
      () async {
        final run = await applyWith(
          installed: '0.9.98.2',
          catalogSupport: false,
        );
        expectBlocked(run, SemanticIncompatibilityReason.updateOtzaria);
      },
    );

    guardedTest(
      'a recognised old version is blocked as updateOtzaria',
      () async {
        final run = await applyWith(installed: '0.9.98');
        expectBlocked(run, SemanticIncompatibilityReason.updateOtzaria);
        expect(
          '${run.warnings.single}',
          AppL10n.strings.libraryDomain.semanticIncompatibleUpdateOtzaria,
        );
      },
    );

    guardedTest('an unknown version is blocked as unproven', () async {
      final run = await applyWith();
      expectBlocked(run, SemanticIncompatibilityReason.otzariaUnproven);
    });

    guardedTest('a newer capabilities file does not prove an older installed '
        'Otzaria', () async {
      final run = await applyWith(
        installed: '0.9.98',
        capabilitiesJson: '{"appVersion":"0.9.99"}',
      );
      expectBlocked(run, SemanticIncompatibilityReason.updateOtzaria);
    });

    guardedTest(
      'an older capabilities file does not hold back a newer installed '
      'Otzaria',
      () async {
        final run = await applyWith(
          installed: '0.9.98.2',
          capabilitiesJson: '{"appVersion":"0.9.97"}',
        );
        expect(run.engine.installs, hasLength(1));
      },
    );

    guardedTest(
      'a capabilities file of another executable proves nothing',
      () async {
        final run = await applyWith(
          launchPath: catalogExecutable(),
          capabilitiesJson:
              '{"appVersion":"0.9.99","exePath":"/elsewhere/otzaria"}',
        );
        expectBlocked(run, SemanticIncompatibilityReason.otzariaUnproven);
      },
    );
    guardedTest('a capabilities file of the same executable proves the '
        'version when none is installed', () async {
      final run = await applyWith(
        launchPath: catalogExecutable(),
        capabilitiesJson: jsonEncode({
          'appVersion': '0.9.98.2',
          'exePath': catalogExecutable(),
        }),
      );
      expect(run.engine.installs, hasLength(1));
    });
  });

  group('an install is only done when the final check says so', () {
    test('confirmed, partial and unconfirmed writes', () {
      const confirmed = SmartSearchStatus(
        state: SmartSearchState.installedVerified,
      );
      expect(LibraryManager.unconfirmedSemanticInstall(confirmed), isNull);
      const half = SmartSearchStatus(
        state: SmartSearchState.readyOnDrive,
        missing: {SmartSearchPart.vectors},
        present: {SmartSearchPart.model},
      );
      final partial = LibraryManager.unconfirmedSemanticInstall(half)!;
      expect(partial.state, SmartSearchState.partial);
      expect(partial.reason, SmartSearchReason.verificationFailed);
      expect(partial.missing, {SmartSearchPart.vectors});
      expect(partial.allClear, isFalse);
      const none = SmartSearchStatus(
        state: SmartSearchState.driveNotMatching,
        reason: SmartSearchReason.driveOtherGeneration,
      );
      final unconfirmed = LibraryManager.unconfirmedSemanticInstall(none)!;
      expect(unconfirmed.state, SmartSearchState.driveNotMatching);
      expect(unconfirmed.reason, SmartSearchReason.verificationFailed);
      expect(
        '${SmartSearchVerificationException(partial)}',
        AppL10n.strings.libraryDomain.semanticStatusVerificationFailed,
      );
    });
  });

  group('setCustomDbPath / currentDbPath', () {
    test('נתיב שנבחר ידנית נשמר ומוחזר בבדיקה הבאה', () async {
      final dbPath = p.join(tempDir.path, 'my-library', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);
      File(dbPath).writeAsStringSync('db');

      final manager = hermeticManager();
      await manager.setCustomDbPath(dbPath);

      expect(await manager.currentDbPath(), dbPath);
      manager.dispose();
    });

    test('נתיב ישן על הכונן נדחה גם כשקובץ המצב ב-logs', () async {
      final onDrive = p.join(dataDir, 'library', 'seforim.db');
      await Directory(p.dirname(onDrive)).create(recursive: true);
      File(onDrive).writeAsBytesSync(buildRealDb(20));
      final logsDir = p.join(dataDir, 'logs');
      await Directory(logsDir).create(recursive: true);
      await File(
        p.join(logsDir, 'library_state.json'),
      ).writeAsString(jsonEncode({'customDbPath': onDrive}));

      final manager = LibraryManager(
        dataDir: dataDir,
        stateDir: logsDir,
        operatingSystem: Platform.isWindows ? 'windows' : 'macos',
        environment: Platform.isWindows
            ? {'APPDATA': p.join(tempDir.path, 'Roaming')}
            : {'HOME': p.join(tempDir.path, 'home')},
      );
      addTearDown(manager.dispose);

      expect(await manager.currentDbPath(), isNot(onDrive));
    });
  });

  /// אוצריא אינה סורקת את ברירת המחדל שלה (`getDatabasePath` נופל ל-`'.'`
  /// כשההגדרה ריקה), ולכן ספרייה טרייה חייבת להיכתב להגדרות שלה — אחרת היא
  /// נפתחת על ספרייה ריקה. הסביבה נדרסת לתיקייה זמנית: הבדיקה לא תיגע
  /// בהגדרות האמיתיות של מי שמריץ אותה.
  group('התקנה טרייה מכוונת את ההגדרות של אוצריא', () {
    late String otzariaRoot;
    late LibraryManager manager;

    /// מנהל עם סביבה מבודדת — `%APPDATA%` ו-`HOME` מצביעים לתיקייה זמנית.
    LibraryManager isolatedManager() {
      otzariaRoot = Platform.isWindows
          ? p.join(tempDir.path, 'Roaming', 'otzaria')
          : p.join(
              tempDir.path,
              'home',
              'Library',
              'Application Support',
              'otzaria',
            );
      return LibraryManager(
        dataDir: dataDir,
        operatingSystem: Platform.isWindows ? 'windows' : 'macos',
        environment: Platform.isWindows
            ? {'APPDATA': p.join(tempDir.path, 'Roaming')}
            : {'HOME': p.join(tempDir.path, 'home')},
      );
    }

    setUp(() {
      manager = isolatedManager();
      addTearDown(manager.dispose);
    });

    /// הבדיקות כאן מחילות בפועל, ולכן הן תלויות ב-zstd ובאוצריא סגורה —
    /// בדיוק כמו שאר בדיקות ה-`applyUpdate`.
    Future<bool> canApply() async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return false;
      }
      if (await const OtzariaProcessGuard().isAnyRunning(
        OtzariaProcessGuard.processNamesFor(Platform.operatingSystem),
      )) {
        markTestSkipped('אוצריא פתוחה — ההחלה נחסמת בכוונה');
        return false;
      }
      return true;
    }

    test('ההגדרה נכתבת, והקורא מוצא אחר כך את אותו מסד', () async {
      if (!await canApply()) return;
      final dbPath = p.join(otzariaRoot, 'books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);

      final notSet = <String>[];
      await manager.applyUpdate(
        freshCheck(dbPath),
        onLibraryLocationNotSet: notSet.add,
      );

      expect(notSet, isEmpty);
      final settings = await const OtzariaSettingsReader().read(otzariaRoot);
      expect(settings?.resolveDbPath(path: p.context), dbPath);
    });

    test(
      'הגדרה שמצביעה על ספרייה קיימת מייצרת התרעה עם סיבה ולא נדרסת',
      () async {
        if (!await canApply()) return;
        await Directory(otzariaRoot).create(recursive: true);
        final other = p.join(tempDir.path, 'old-library', 'books');
        await Directory(other).create(recursive: true);
        await File(p.join(other, 'seforim.db')).writeAsString('x');
        await const OtzariaSettingsWriter().pointLibraryAt(
          dataRootPath: otzariaRoot,
          dbPath: p.join(other, 'seforim.db'),
        );

        final dbPath = p.join(tempDir.path, 'usb', 'seforim.db');
        await Directory(p.dirname(dbPath)).create(recursive: true);

        final notSet = <String>[];
        final reasons = <String>[];
        await manager.applyUpdate(
          freshCheck(dbPath),
          onLibraryLocationNotSet: notSet.add,
          onLibraryLocationFailure: reasons.add,
        );

        expect(notSet, [dbPath]);
        expect(reasons, hasLength(1));
        expect(reasons.single, contains(p.join(other, 'seforim.db')));
        final settings = await const OtzariaSettingsReader().read(otzariaRoot);
        expect(settings?.libraryPath, other);
      },
    );

    test('הגדרה שמצביעה למיקום שאינו זמין אינה נדרסת', () async {
      if (!await canApply()) return;
      await Directory(otzariaRoot).create(recursive: true);
      final gone = p.join(tempDir.path, 'unplugged', 'books');
      await const OtzariaSettingsWriter().pointLibraryAt(
        dataRootPath: otzariaRoot,
        dbPath: p.join(gone, 'seforim.db'),
      );

      final dbPath = p.join(tempDir.path, 'usb', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);

      final notSet = <String>[];
      final reasons = <String>[];
      await manager.applyUpdate(
        freshCheck(dbPath),
        onLibraryLocationNotSet: notSet.add,
        onLibraryLocationFailure: reasons.add,
      );

      expect(notSet, [dbPath]);
      expect(reasons.single, contains(gone));
      final settings = await const OtzariaSettingsReader().read(otzariaRoot);
      expect(settings?.libraryPath, gone);
    });

    test('הגדרה שמצביעה למקום ריק מכוונת מחדש אל הספרייה שהותקנה', () async {
      if (!await canApply()) return;
      await Directory(otzariaRoot).create(recursive: true);
      final empty = p.join(tempDir.path, 'empty-library', 'books');
      await Directory(empty).create(recursive: true);
      await const OtzariaSettingsWriter().pointLibraryAt(
        dataRootPath: otzariaRoot,
        dbPath: p.join(empty, 'seforim.db'),
      );

      final dbPath = p.join(tempDir.path, 'usb', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);

      final notSet = <String>[];
      await manager.applyUpdate(
        freshCheck(dbPath),
        onLibraryLocationNotSet: notSet.add,
      );

      expect(notSet, isEmpty);
      final settings = await const OtzariaSettingsReader().read(otzariaRoot);
      expect(settings?.resolveDbPath(path: p.context), dbPath);
    });

    test('קופסה שלא ניתן לקרוא אינה נכתבת', () async {
      if (!await canApply()) return;
      await Directory(otzariaRoot).create(recursive: true);
      final boxFile = File(p.join(otzariaRoot, 'app_preferences.hive'));
      await boxFile.writeAsString('לא קופסת Hive בכלל');
      final before = await boxFile.readAsString();

      final dbPath = p.join(otzariaRoot, 'books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);

      final notSet = <String>[];
      final reasons = <String>[];
      await manager.applyUpdate(
        freshCheck(dbPath),
        onLibraryLocationNotSet: notSet.add,
        onLibraryLocationFailure: reasons.add,
      );

      expect(notSet, [dbPath]);
      expect(reasons, hasLength(1));
      expect(reasons.single, contains(otzariaRoot));
      expect(await boxFile.readAsString(), before);
    });

    test('שורש נתונים שאינו קיים ואוצריא אינה מותקנת — לא נוצר כלום', () async {
      if (!await canApply()) return;
      final dbPath = p.join(tempDir.path, 'books', 'seforim.db');
      await Directory(p.dirname(dbPath)).create(recursive: true);

      final notSet = <String>[];
      await manager.applyUpdate(
        freshCheck(dbPath),
        onLibraryLocationNotSet: notSet.add,
      );

      expect(notSet, [dbPath]);
      expect(await Directory(otzariaRoot).exists(), isFalse);
    });
  });

  group('peekLatestOnlineVersion — הפעולה היחידה בבדיקה שנוגעת ברשת', () {
    test('כשל רשת הוא תוצאה רגילה: זורק, ולא משאיר את המודול פגום', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      await installExistingDb(5, appliedTag: 'v5');
      await writeMirror(
        tag: 'v5',
        compressedDb: compressWithZstd(bindings, buildRealDb(5)),
      );

      await _withoutNetwork((_) async {
        final manager = hermeticManager();

        // "אין רשת" — הקורא אמור לבלוע את זה, לא להציג שגיאה חוסמת.
        await expectLater(manager.peekLatestOnlineVersion(), throwsA(anything));

        // ובכל זאת הבדיקה האופליינית ממשיכה לעבוד בדיוק כמו קודם.
        final check = await manager.checkForUpdate();
        expect(check.plan!.kind, LibraryUpdatePlanKind.none);
        manager.dispose();
      });
    });

    Map<String, Object?> release(
      String tag,
      List<String> assets, {
      bool draft = false,
      bool prerelease = false,
    }) => {
      'tag_name': tag,
      'draft': draft,
      'prerelease': prerelease,
      'assets': [
        for (final name in assets)
          {
            'name': name,
            'size': 10,
            'browser_download_url': 'https://example.invalid/$tag/$name',
          },
      ],
    };

    Future<List<String>> withReleases(
      List<Map<String, Object?>> releases,
      Future<void> Function() body,
    ) async {
      final vectorTags = <String>[];
      await storeCatalog(p.join(dataDir, 'mirror', 'semantic'));
      await http.runWithClient(
        body,
        () => MockClient((request) async {
          if (request.url.host == 'raw.githubusercontent.com') {
            return http.Response('', 503);
          }
          final path = request.url.path;
          if (path == '/repos/Otzaria/SeforimLibrary/releases') {
            return http.Response(jsonEncode(releases), 200);
          }
          final vectorsPrefix =
              '/repos/Otzaria/SeforimLibrary/releases/tags/${fixtureModel.prefix}';
          if (path.startsWith(vectorsPrefix)) {
            vectorTags.add(path.substring(vectorsPrefix.length));
            return http.Response('', 404);
          }
          fail('unexpected request ${request.url}');
        }),
      );
      return vectorTags;
    }

    test(
      'הגרסה הגבוהה שנושאת תוכן מסד נבחרת, והתג שלה עובר לחיפוש החכם',
      () async {
        final vectorTags = await withReleases(
          [
            release('v40-20261010000000', ['seforim.db.zst'], draft: true),
            release('v35-20261005000000', ['notes.txt']),
            release('lines-snapshot-sha256-abc', ['lines.json']),
            release('v33-20261003000000', [
              'patch-v31-v33.db.zst.manifest.json',
            ], prerelease: true),
            release('v29-20260920000000', ['seforim.db.zst']),
            release('v30-20260930165019', [
              'patch-v30-v31.db.zst.manifest.json',
            ]),
          ],
          () async {
            final manager = hermeticManager();
            try {
              expect(await manager.peekLatestOnlineVersion(), 31);
              expect(await manager.peekPendingSemanticSearch(), isFalse);
              manager.allowPrerelease = true;
              expect(await manager.peekLatestOnlineVersion(), 33);
              expect(await manager.peekPendingSemanticSearch(), isFalse);
            } finally {
              manager.dispose();
            }
          },
        );
        expect(vectorTags, ['v30-20260930165019', 'v33-20261003000000']);
      },
    );

    test('בלי release שנושא תוכן מסד — null, ואין בדיקת חיפוש חכם', () async {
      final vectorTags = await withReleases(
        [
          release('v35-20261005000000', ['notes.txt']),
          release('v34-20261004000000', ['seforim.db.zst'], draft: true),
        ],
        () async {
          final manager = hermeticManager();
          try {
            expect(await manager.peekLatestOnlineVersion(), isNull);
            expect(await manager.peekPendingSemanticSearch(), isFalse);
          } finally {
            manager.dispose();
          }
        },
      );
      expect(vectorTags, isEmpty);
    });
  });
}

class _CountingSettingsReader extends OtzariaSettingsReader {
  _CountingSettingsReader({this.settings});

  final OtzariaSettings? settings;
  final Map<String, int> reads = {};

  @override
  Future<OtzariaSettings?> read(String dataRootPath) {
    reads.update(dataRootPath, (count) => count + 1, ifAbsent: () => 1);
    final fixed = settings;
    return fixed != null ? Future.value(fixed) : super.read(dataRootPath);
  }
}

/// מריץ [body] בזון שבו כל שימוש ב-HTTP זורק — כך "נפילה לרשת" בקוד הנבדק
/// הופכת לכשל בדיקה ולא לתוצאה שקטה. [body] מקבל פונקציה שמחזירה כמה
/// לקוחות HTTP נוצרו (יצירה מותרת; שימוש אינו).
Future<void> _withoutNetwork(Future<void> Function(int Function()) body) {
  var created = 0;
  return HttpOverrides.runZoned<Future<void>>(
    () => body(() => created),
    createHttpClient: (_) {
      created++;
      return _NoNetworkHttpClient();
    },
  );
}

/// לקוח HTTP שכל פעולה בו זורקת. `close` והצבת מאפיינים מותרים — הם מה
/// שקורה ב-`dispose` ובבנאי, ואינם גישה לרשת.
class _NoNetworkHttpClient implements HttpClient {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter || invocation.memberName == #close) return null;
    throw StateError('הבדיקה ניגשה לרשת: ${invocation.memberName}');
  }
}

class _GatedApplier extends LibraryUpdateApplier {
  _GatedApplier(this.newDbBytes);

  final Uint8List newDbBytes;
  final staged = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<void> applyFullDownload({
    required LibraryUpdatePlan plan,
    required String dbPath,
    void Function(LibraryApplyProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    File('$dbPath.new').writeAsBytesSync(newDbBytes);
    File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');
    File('$dbPath.download.zst').writeAsStringSync('staged');
    staged.complete();
    await gate.future;
    File('$dbPath.new').renameSync(dbPath);
    File('$dbPath.applying').deleteSync();
  }
}

/// A guard that never probes the real machine: a slow or failed probe counts
/// as "Otzaria is running" and would fail a hermetic apply.
class _NeverRunningGuard extends OtzariaProcessGuard {
  const _NeverRunningGuard();

  @override
  Future<bool> isAnyRunning(List<String> processNames) async => false;
}

class _ThrowingVersionReader extends LocalDbVersionReader {
  const _ThrowingVersionReader();

  @override
  Future<LocalDbVersion> readInIsolate(String dbPath) async =>
      throw StateError('locked');
}
