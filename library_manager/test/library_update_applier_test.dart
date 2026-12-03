import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/zstd_file_decompressor.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'support/db_fixtures.dart';
import 'support/zstd_fixtures.dart';

/// בדיקות ל-[LibraryUpdateApplier] — הרכיב היחיד שכותב בפועל ל-`seforim.db`
/// החי. שלושת הדברים שנשמרים כאן הם בדיוק אלה שכבר נשברו פעם: כלל ה-isolate
/// (ארגומנטים שניתן לשלוח + `AppL10n` שאינו נורש), מסלול ה-fullDownload
/// שזורם לקובץ צדדי ורק אז מחליף, וחסימת עדכון כשאוצריא פתוחה.
void main() {
  final bindings = nativeZstd();

  late Directory tempDir;
  late String dbPath;
  late LibraryUpdateApplier applier;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('library-applier-test-');
    dbPath = p.join(tempDir.path, 'books', 'seforim.db');
    await Directory(p.dirname(dbPath)).create(recursive: true);
    applier = LibraryUpdateApplier(processGuard: const _FakeGuard(false));
  });

  tearDown(() async {
    applier.dispose();
    AppL10n.use(AppLanguage.hebrew);
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  /// מייצר תוכנית fullDownload שמצביעה על קובץ `.zst` **מקומי** — בדיוק כמו
  /// מראה offline, שבה ה-`downloadUrl` הוא נתיב על הדיסק ולא כתובת רשת.
  LibraryUpdatePlan fullPlanFor(
    String compressedPath, {
    int localVersion = 4,
    int? targetVersion = 5,
    String? digest,
  }) {
    return LibraryUpdatePlan.fullDownload(
      localVersion: localVersion,
      targetVersion: targetVersion,
      asset: ReleaseAsset(
        name: 'seforim.db.zst',
        downloadUrl: compressedPath,
        size: File(compressedPath).lengthSync(),
        id: 12345,
        digest: digest,
      ),
      releaseTag: 'v${targetVersion ?? 0}',
    );
  }

  String writeCompressed(String name, Uint8List payload) {
    final path = p.join(tempDir.path, name);
    File(path).writeAsBytesSync(compressWithZstd(bindings!, payload));
    return path;
  }

  group('כלל ה-isolate', () {
    test('הארגומנטים של _isolateApplyPatch ניתנים לשליחה ל-isolate', () async {
      final manifest = _manifest();
      final args = (dbPath, '$dbPath.patch', manifest, AppLanguage.english);

      // סבב מלא: שליחה ל-isolate וחזרה. אם אחד מהטיפוסים לא היה sendable,
      // כאן הייתה נזרקת "Illegal argument in isolate message" — הקריסה
      // שהפילה את המנגנון בעבר.
      final back = await _roundTripThroughIsolate(args);

      expect(back.$1, dbPath);
      expect(back.$2, '$dbPath.patch');
      expect(back.$3, manifest);
      expect(back.$4, AppLanguage.english);
    });

    test(
      'בקרה שלילית: סוגר שתופס אובייקט שאינו ניתן לשליחה אכן נכשל',
      () async {
        // מוכיח שהבדיקה שלמעלה באמת מבחינה: סוגר שגורר איתו אובייקט לא-sendable
        // (כאן ReceivePort) זורק בדיוק את השגיאה שהפילה את המנגנון בעבר.
        final port = ReceivePort();
        await expectLater(
          Isolate.run(() => port.hashCode),
          throwsArgumentError,
        );
        port.close();
      },
    );

    test(
      'Isolate.run אינו יורש את AppL10n — חייבים להעביר שפה ולהפעילה',
      () async {
        AppL10n.use(AppLanguage.english);

        // בלי העברה מפורשת ההודעה שנוצרת בתוך ה-isolate חוזרת לעברית.
        expect(
          await _mirrorMissingInIsolate(null),
          AppL10n.stringsFor(AppLanguage.hebrew).libraryDomain.mirrorMissing,
        );
        // עם `AppL10n.use(language)` בראש הפונקציה — התרגום הנכון.
        expect(
          await _mirrorMissingInIsolate(AppLanguage.english),
          AppL10n.stringsFor(AppLanguage.english).libraryDomain.mirrorMissing,
        );
      },
    );
  });

  group('חסימה כשאוצריא רצה', () {
    test('applyFullDownload נחסם ולא נוגע בדיסק', () async {
      applier = LibraryUpdateApplier(processGuard: const _FakeGuard(true));
      File(dbPath).writeAsStringSync('OLD');
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3]));

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(isA<OtzariaIsRunningException>()),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD');
      expect(File('$dbPath.download.zst').existsSync(), isFalse);
    });

    test('applyDelta נחסם לפני ההורדה הראשונה', () async {
      applier = LibraryUpdateApplier(processGuard: const _FakeGuard(true));

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 5,
            steps: [_edge()],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<OtzariaIsRunningException>()),
      );
    });
  });

  group('שמירת סוג התוכנית', () {
    setUp(() {
      applier = LibraryUpdateApplier(processGuard: const _FakeGuard(false));
    });

    test('applyDelta על תוכנית שאינה delta נכשל מיד', () async {
      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.none(localVersion: 5),
          dbPath: dbPath,
        ),
        throwsStateError,
      );
    });

    test('applyFullDownload על תוכנית שאינה fullDownload נכשל מיד', () async {
      await expectLater(
        applier.applyFullDownload(
          plan: LibraryUpdatePlan.none(localVersion: 5),
          dbPath: dbPath,
        ),
        throwsStateError,
      );
    });
  });

  group('applyDelta', () {
    test(
      'reserves the live database rollback journal before extracting',
      () async {
        final original = Uint8List(8192);
        File(dbPath).writeAsBytesSync(original);
        final edge = _edge();
        final patchBytes = edge.manifest.patchFiles.single.uncompressedSize;
        final free = 2 * patchBytes + DiskSpaceProbe.defaultHeadroomBytes;
        final tight = LibraryUpdateApplier(
          processGuard: const _FakeGuard(false),
          freeBytesFor: (_) => free,
        );
        addTearDown(tight.dispose);

        await expectLater(
          tight.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 4,
              targetVersion: 5,
              steps: [edge],
            ),
            dbPath: dbPath,
          ),
          throwsA(
            isA<LibraryApplyException>().having(
              (e) => e.message,
              'message',
              AppL10n.strings.libraryDomain.notEnoughDiskSpace(
                p.dirname(dbPath),
                DiskSpaceProbe.formatBytes(original.length + 2 * patchBytes),
                DiskSpaceProbe.formatBytes(free),
              ),
            ),
          ),
        );
        expect(File(dbPath).readAsBytesSync(), original);
        expect(File('$dbPath.applying').existsSync(), isFalse);
      },
    );

    setUp(() {
      applier = LibraryUpdateApplier(processGuard: const _FakeGuard(false));
    });

    test('קובץ patch שאין לו כתובת — ההודעה מגיעה מ-otzaria_l10n', () async {
      final edge = PatchEdge(
        manifest: _manifest(),
        patchFileUrls: const {}, // אין כתובת לקובץ שה-manifest דורש
        manifestUrl: 'manifest.json',
      );

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 5,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.patchUrlMissing('patch-v4-v5.db.zst'),
          ),
        ),
      );
    });

    test('מוחק נעילות patch שאינן בתוכנית ומשאיר את שלה', () async {
      final tmp = Directory(
        const OfflineLibraryDbRecoveryService().patchTmpDirFor(dbPath),
      )..createSync(recursive: true);
      const stale = [
        'patch-v35-v37.db.lock',
        'patch-v37-v38.db.lock',
        'patch-v37-v38.db.zst.lock',
      ];
      const kept = [
        'patch-v4-v5.db.lock',
        'patch-v4-v5.db.zst.lock',
        'verify_total_bytes.txt',
        'verify_table_bytes.json',
      ];
      for (final name in [...stale, ...kept]) {
        File(p.join(tmp.path, name)).writeAsStringSync('');
      }
      final edge = PatchEdge(
        manifest: _manifest(),
        patchFileUrls: const {},
        manifestUrl: 'manifest.json',
      );

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 5,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<LibraryApplyException>()),
      );

      for (final name in stale) {
        expect(
          File(p.join(tmp.path, name)).existsSync(),
          isFalse,
          reason: name,
        );
      }
      for (final name in kept) {
        expect(File(p.join(tmp.path, name)).existsSync(), isTrue, reason: name);
      }
    });

    test('ביטול נבדק לפני כל שלב, עם ההודעה מ-otzaria_l10n', () async {
      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 4,
            targetVersion: 5,
            steps: [_edge()],
          ),
          dbPath: dbPath,
          isCancelled: () => true,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.updateCancelled,
          ),
        ),
      );
    });

    test('תוכנית delta ריקה מסיימת בשלב done בלי לגעת ב-DB', () async {
      final stages = <LibraryApplyStage>[];
      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 5,
          targetVersion: 5,
          steps: const [],
        ),
        dbPath: dbPath,
        onProgress: (progress) => stages.add(progress.stage),
      );

      expect(stages, [LibraryApplyStage.done]);
      expect(File(dbPath).existsSync(), isFalse);
    });
  });

  group('applyFullDownload (מסלול זרימה)', () {
    setUp(() {
      applier = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        verifyExtractedDb: _fakeVerifier(5),
      );
    });

    test(
      'מחלץ לקובץ צדדי ומחליף ב-rename — ה-DB הישן שלם עד הרגע האחרון',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }

        // 3MB — מספיק כדי שהחילוץ יעבור כמה סבבי חוצץ, כלומר מסלול הזרימה
        // האמיתי ולא one-shot בזיכרון.
        final payload = pseudoRandomBytes(3 * 1024 * 1024);
        final compressedPath = writeCompressed('seforim.db.zst', payload);
        File(dbPath).writeAsStringSync('OLD DB');
        // שאריות של אוצריא שקרסה — חייבות להיעלם יחד עם ה-DB הישן.
        File('$dbPath-wal').writeAsStringSync('wal');
        File('$dbPath-shm').writeAsStringSync('shm');

        final stages = <LibraryApplyStage>[];
        var stagedFileLength = -1;
        var dbStillOldWhileStaging = false;
        await applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
          onProgress: (progress) {
            // שלב ההורדה מדווח פר-צ'אנק; מעניין כאן רק סדר השלבים.
            if (stages.isEmpty || stages.last != progress.stage) {
              stages.add(progress.stage);
            }
            if (progress.stage == LibraryApplyStage.writingFullDb) {
              // ברגע הזה החילוץ כבר הסתיים אל `<db>.new`, וה-DB הישן עדיין
              // במקומו — זה מה שהופך את ההחלפה ל-rename ולא לכתיבה על החי.
              stagedFileLength = File('$dbPath.new').lengthSync();
              dbStillOldWhileStaging =
                  File(dbPath).readAsStringSync() == 'OLD DB';
            }
          },
        );

        expect(stagedFileLength, payload.length);
        expect(dbStillOldWhileStaging, isTrue);
        expect(File(dbPath).readAsBytesSync(), payload);
        // האימות קודם לכתיבה — מסד פגום נעצר בעוד ה-DB החי שלם, כמו באוצריא.
        // אין שלב הורדה: המקור מקומי, ומחלצים ממנו ישירות בלי להעתיקו.
        expect(stages, [
          LibraryApplyStage.decompressingFullDb,
          LibraryApplyStage.verifying,
          LibraryApplyStage.writingFullDb,
          LibraryApplyStage.done,
        ]);

        // המראה עצמה אינה נמחקת — היא הכונן שממנו יתקינו גם במחשב הבא.
        expect(File(compressedPath).existsSync(), isTrue);
        // אין שאריות: לא הקובץ הדחוס, לא הצדדי, לא גיבוי/סימון, ולא wal/shm.
        expect(File('$dbPath.new').existsSync(), isFalse);
        expect(File('$dbPath.download.zst').existsSync(), isFalse);
        expect(File('$dbPath.backup').existsSync(), isFalse);
        expect(File('$dbPath.applying').existsSync(), isFalse);
        expect(File('$dbPath-wal').existsSync(), isFalse);
        expect(File('$dbPath-shm').existsSync(), isFalse);
      },
    );

    test('התקנה טרייה: יוצר את התיקייה וכותב DB חדש בלי גיבוי', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final payload = pseudoRandomBytes(64 * 1024);
      final compressedPath = writeCompressed('fresh.db.zst', payload);
      final freshDbPath = p.join(tempDir.path, 'new-library', 'seforim.db');

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath, localVersion: 0),
        dbPath: freshDbPath,
      );

      expect(File(freshDbPath).readAsBytesSync(), payload);
      // אין DB קודם — אין מה לגבות, ולכן גם אין סימון/גיבוי בכלל.
      expect(File('$freshDbPath.backup').existsSync(), isFalse);
      expect(File('$freshDbPath.applying').existsSync(), isFalse);
    });

    test(
      'שאריות `<db>.new` מריצה שקרסה נדרסות במקום להיכתב לתוך ה-DB',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }

        final payload = pseudoRandomBytes(128 * 1024);
        final compressedPath = writeCompressed('seforim.db.zst', payload);
        File(dbPath).writeAsStringSync('OLD DB');
        // בדיוק מה שנשאר אחרי קריסה באמצע apply קודם.
        File('$dbPath.new').writeAsStringSync('חצי מסד מריצה שקרסה');
        File('$dbPath.download.zst').writeAsStringSync('הורדה חלקית');
        File('$dbPath.download.zst.seg-1').writeAsStringSync('טווח');
        File('$dbPath.download.zst.segments').writeAsStringSync('{}');

        await applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        );

        expect(File(dbPath).readAsBytesSync(), payload);
        expect(File('$dbPath.new').existsSync(), isFalse);
        expect(File('$dbPath.download.zst').existsSync(), isFalse);
        expect(File('$dbPath.download.zst.seg-1').existsSync(), isFalse);
        expect(File('$dbPath.download.zst.segments').existsSync(), isFalse);
      },
    );

    // אין גיבוי בשום שלב — גם לא באמצע ההחלה, כשה-DB הישן עוד קיים.
    test('החלפת DB קיים אינה יוצרת עותק גיבוי בשום שלב', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final payload = pseudoRandomBytes(32 * 1024);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      File(dbPath).writeAsStringSync('OLD DB');
      var sawBackup = false;

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath),
        dbPath: dbPath,
        onProgress: (progress) {
          if (File('$dbPath.backup').existsSync()) sawBackup = true;
        },
      );

      expect(sawBackup, isFalse);
      expect(File('$dbPath.backup').existsSync(), isFalse);
      expect(File(dbPath).readAsBytesSync(), payload);
    });

    test('קובץ דחוס פגום: זורק ומנקה את שני הקבצים הזמניים', () async {
      final compressedPath = p.join(tempDir.path, 'corrupt.db.zst');
      // ראש frame תקין של zstd ואחריו זבל — עובר את בדיקת הגודל ונופל בחילוץ.
      File(compressedPath).writeAsBytesSync(
        Uint8List.fromList([
          0x28,
          0xB5,
          0x2F,
          0xFD,
          ...List<int>.filled(64, 0x5A),
        ]),
      );
      File(dbPath).writeAsStringSync('OLD DB');
      final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
        ..writeAsStringSync('token\netag\nverified');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath, digest: 'sha256:${'a' * 64}'),
          dbPath: dbPath,
        ),
        throwsA(
          bindings == null
              ? isA<LibraryApplyException>()
              : isA<PatchDownloadException>().having(
                  (e) => e.message,
                  'message',
                  AppL10n.strings.libraryDomain.localFileHashMismatch(
                    compressedPath,
                  ),
                ),
        ),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File('$dbPath.download.zst').existsSync(), isFalse);
      // issue #249: נכס שנפגם בכונן נמחק עם סימון האימות, כדי שההורדה הבאה תביא אחר.
      if (bindings == null) {
        expect(File(compressedPath).existsSync(), isTrue);
      } else {
        expect(File(compressedPath).existsSync(), isFalse);
        expect(sidecar.existsSync(), isFalse);
      }
    });

    test(
      'מראה לקריאה בלבד: נכס שנכשל ב-sha256 והסימון שלו אינם נמחקים',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        applier = LibraryUpdateApplier(
          processGuard: const _FakeGuard(false),
          mirrorReadOnly: true,
        );
        final compressedPath = p.join(tempDir.path, 'corrupt.db.zst');
        File(compressedPath).writeAsBytesSync(
          Uint8List.fromList([
            0x28,
            0xB5,
            0x2F,
            0xFD,
            ...List.filled(64, 0x5A),
          ]),
        );
        File(dbPath).writeAsStringSync('OLD DB');
        final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
          ..writeAsStringSync('token\netag\nverified');

        await expectLater(
          applier.applyFullDownload(
            plan: fullPlanFor(compressedPath, digest: 'sha256:${'a' * 64}'),
            dbPath: dbPath,
          ),
          throwsA(isA<PatchDownloadException>()),
        );

        expect(File(compressedPath).existsSync(), isTrue);
        expect(sidecar.existsSync(), isTrue);
      },
    );

    test('קובץ דחוס פגום בלי digest: נשאר, ורק סימון האימות נמחק', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final compressedPath = p.join(tempDir.path, 'corrupt.db.zst');
      File(compressedPath).writeAsBytesSync(
        Uint8List.fromList([0x28, 0xB5, 0x2F, 0xFD, ...List.filled(64, 0x5A)]),
      );
      File(dbPath).writeAsStringSync('OLD DB');
      final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
        ..writeAsStringSync('token\netag\nverified');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(isA<PatchDownloadException>()),
      );
      expect(File(compressedPath).existsSync(), isTrue);
      expect(sidecar.existsSync(), isFalse);
    });

    test(
      'קריאה אחת שגויה של מסד מלא תקין בכונן: הקובץ והסימון נשארים',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final compressedPath = writeCompressed(
          'seforim.db.zst',
          pseudoRandomBytes(4096),
        );
        final real = Sha256Stream.ofBytes(
          File(compressedPath).readAsBytesSync(),
        );
        final flaky = LibraryUpdateApplier(
          processGuard: const _FakeGuard(false),
          streamFile:
              (
                sourcePath,
                destPath, {
                onProgress,
                onOutputProgress,
                onSourceDigest,
                onOutputDigest,
                isCancelled,
                maxOutputBytes,
              }) async {
                onSourceDigest?.call('f' * 64);
                return true;
              },
        );
        addTearDown(flaky.dispose);
        File(dbPath).writeAsStringSync('OLD DB');
        final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
          ..writeAsStringSync('token\netag\nverified');

        await expectLater(
          flaky.applyFullDownload(
            plan: fullPlanFor(compressedPath, digest: 'sha256:$real'),
            dbPath: dbPath,
          ),
          throwsA(
            isA<PatchDownloadException>().having(
              (e) => e.message,
              'message',
              AppL10n.strings.libraryDomain.localFileHashMismatch(
                compressedPath,
              ),
            ),
          ),
        );
        expect(File(compressedPath).existsSync(), isTrue);
        expect(sidecar.existsSync(), isTrue);
      },
    );

    test('כשל משאבים של zstd במסד מלא מקומי אינו "קובץ פגום"', () async {
      final failing = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) async => throw ZstdResourceException(
              AppL10n.strings.libraryDomain.zstdContextCreationFailed,
            ),
      );
      addTearDown(failing.dispose);
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List(8));
      File(dbPath).writeAsStringSync('OLD DB');
      final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
        ..writeAsStringSync('token\netag\nverified');

      await expectLater(
        failing.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(isA<ZstdResourceException>()),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(sidecar.existsSync(), isTrue);
      expect(File(compressedPath).existsSync(), isTrue);
    });

    // הגודל שנכתב מושווה להצהרת כותרת ה-frame, ורק `<` נחשב כשל. ארכיון
    // מרובה-frames מפיק **יותר** מהצהרת ה-frame הראשון (`contentSizeOf` קורא
    // אותו לבדו), ולכן `!=` היה דוחה חילוץ תקין לגמרי. זה השומר על הבחירה.
    test('ארכיון מרובה-frames מפיק יותר מההצהרה ואינו נדחה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final first = pseudoRandomBytes(16 * 1024);
      final second = pseudoRandomBytes(8 * 1024);
      final compressedPath = p.join(tempDir.path, 'multi.db.zst');
      File(compressedPath).writeAsBytesSync(
        Uint8List.fromList([
          ...compressWithZstd(bindings, first),
          ...compressWithZstd(bindings, second),
        ]),
      );

      // ההצהרה היא של ה-frame הראשון בלבד — קטנה מהתוכן שייכתב בפועל.
      expect(ZstdFileDecompressor.contentSizeOf(compressedPath), first.length);

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath),
        dbPath: dbPath,
      );

      expect(File(dbPath).readAsBytesSync(), [...first, ...second]);
      expect(File('$dbPath.new').existsSync(), isFalse);
    });

    test('חילוץ שמפיק קובץ ריק נדחה עם ההודעה מ-otzaria_l10n', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      // frame תקין לגמרי שתוכנו אפס בתים — חילוץ "מצליח" ומשאיר DB ריק.
      final compressedPath = writeCompressed('empty.db.zst', Uint8List(0));
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.fullDbExtractionFailed,
          ),
        ),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File('$dbPath.download.zst').existsSync(), isFalse);
    });

    // מסלול המראה מחלץ **ישירות** מהקובץ שעל הכונן, ולכן שני הדברים שאסור
    // שיישברו הם הבדיקה המקדימה שהוא באמת מה שהובטח, והכלל שהוא לעולם אינו
    // נמחק — הוא הכונן שממנו יתקינו גם במחשב הבא.
    test('מקור מקומי בגודל שאינו כמובטח נדחה, והמראה נשארת במקומה', () async {
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3]));
      File(dbPath).writeAsStringSync('OLD DB');
      final plan = fullPlanFor(compressedPath);
      // הנכס גדל אחרי שהתוכנית נבנתה — בדיוק העתקה חלקית לכונן.
      File(compressedPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4]));

      await expectLater(
        applier.applyFullDownload(plan: plan, dbPath: dbPath),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.localFileSizeMismatch(
              3,
              4,
              compressedPath,
            ),
          ),
        ),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File(compressedPath).existsSync(), isTrue);
    });

    test('מקור מקומי חסר נדחה בהודעה שאומרת איזה קובץ', () async {
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3]));
      final plan = fullPlanFor(compressedPath);
      File(compressedPath).deleteSync();
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(plan: plan, dbPath: dbPath),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.localFileNotFound(compressedPath),
          ),
        ),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
    });

    test('ביטול לפני החילוץ עוצר בלי לגעת ב-DB', () async {
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3]));
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
          isCancelled: () => true,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.updateCancelled,
          ),
        ),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      // המקור נשאר — הביטול נוגע רק במה שהתוכנה עמדה ליצור.
      expect(File(compressedPath).existsSync(), isTrue);
    });

    test('digest פגום נאכף — ה-sha256 מועבר מהתוכנית להורדה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final compressedPath = writeCompressed(
        'seforim.db.zst',
        pseudoRandomBytes(4096),
      );
      File(dbPath).writeAsStringSync('OLD DB');
      final sidecar = File(PatchDownloader.resumeSidecarPath(compressedPath))
        ..writeAsStringSync('token\netag\nverified');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath, digest: 'sha256:${'a' * 64}'),
          dbPath: dbPath,
        ),
        throwsA(isA<PatchDownloadException>()),
      );
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      // issue #249: ה-sha256 נכשל — הנכס נמחק עם סימונו, וההורדה הבאה מביאה אחר.
      expect(File(compressedPath).existsSync(), isFalse);
      expect(sidecar.existsSync(), isFalse);
    });

    test('digest בפורמט אחר מתעלמים ממנו במקום להיכשל', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final payload = pseudoRandomBytes(4096);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      File(dbPath).writeAsStringSync('OLD DB');

      // רק `sha256:` נתמך; כל דבר אחר אינו אימות שאנחנו יודעים לבצע.
      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath, digest: 'md5:${'a' * 32}'),
        dbPath: dbPath,
      );

      expect(File(dbPath).readAsBytesSync(), payload);
    });
  });

  group('applyFullDownload — בדיקת מקום פנוי לפני החילוץ', () {
    const payloadSize = 3 * 1024 * 1024;

    LibraryUpdateApplier withFreeBytes(int? Function(String path) probe) =>
        applier = LibraryUpdateApplier(
          processGuard: const _FakeGuard(false),
          verifyExtractedDb: _fakeVerifier(5),
          freeBytesFor: probe,
        );

    test('חוסר ידוע במקום עוצר לפני החילוץ, עם הדרוש והפנוי בהודעה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final compressedPath = writeCompressed(
        'seforim.db.zst',
        pseudoRandomBytes(payloadSize),
      );
      File(dbPath).writeAsStringSync('OLD DB');
      final probed = <String>[];
      withFreeBytes((path) {
        probed.add(path);
        return 1 << 20;
      });

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.notEnoughDiskSpace(
              p.dirname(dbPath),
              DiskSpaceProbe.formatBytes(3 << 20),
              DiskSpaceProbe.formatBytes(1 << 20),
            ),
          ),
        ),
      );
      expect(probed, [p.dirname(dbPath)]);
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File(compressedPath).existsSync(), isTrue);
    });

    test('הרזרבה נספרת בדיוק: בייט אחד פחות חוסם, הסכום המדויק עובר', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final payload = pseudoRandomBytes(payloadSize);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      const exact = payloadSize + DiskSpaceProbe.defaultHeadroomBytes;

      withFreeBytes((_) => exact - 1);
      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(isA<LibraryApplyException>()),
      );
      applier.dispose();

      withFreeBytes((_) => exact);
      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath),
        dbPath: dbPath,
      );
      expect(File(dbPath).readAsBytesSync(), payload);
    });

    test('הורדה מהרשת בטווחים מוסיפה לדרוש את הטווח הגדול ביותר', () async {
      const size = 100 << 20;
      final probe = PatchDownloader(decompress: (_) async => null);
      final connections = probe.maxConnections;
      probe.dispose();
      const free = size + DiskSpaceProbe.defaultHeadroomBytes;
      withFreeBytes((_) => free);

      await expectLater(
        applier.applyFullDownload(
          plan: LibraryUpdatePlan.fullDownload(
            localVersion: 4,
            targetVersion: 5,
            asset: const ReleaseAsset(
              name: 'seforim.db.zst',
              downloadUrl: 'https://example.invalid/seforim.db.zst',
              size: size,
            ),
            releaseTag: 'v5',
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.notEnoughDiskSpace(
              p.dirname(dbPath),
              DiskSpaceProbe.formatBytes(
                size + (size + connections - 1) ~/ connections,
              ),
              DiskSpaceProbe.formatBytes(free),
            ),
          ),
        ),
      );
    });

    test('הורדה מהרשת מתחת לסף הטווחים אינה מוסיפה לדרוש', () async {
      final probe = PatchDownloader(decompress: (_) async => null);
      final size = probe.segmentThresholdBytes - 1;
      probe.dispose();
      withFreeBytes((_) => size + DiskSpaceProbe.defaultHeadroomBytes);

      // הביטול נתפס בכניסה להורדה, כלומר רק אחרי שבדיקת המקום עברה.
      await expectLater(
        applier.applyFullDownload(
          plan: LibraryUpdatePlan.fullDownload(
            localVersion: 4,
            targetVersion: 5,
            asset: ReleaseAsset(
              name: 'seforim.db.zst',
              downloadUrl: 'https://example.invalid/seforim.db.zst',
              size: size,
            ),
            releaseTag: 'v5',
          ),
          dbPath: dbPath,
          isCancelled: () => true,
        ),
        throwsA(isA<PatchDownloadCancelled>()),
      );
    });

    test('מדידה שנכשלה (null) אינה חוסמת', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final payload = pseudoRandomBytes(64 * 1024);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      withFreeBytes((_) => null);

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath),
        dbPath: dbPath,
      );
      expect(File(dbPath).readAsBytesSync(), payload);
    });
  });

  group('applyFullDownload — סימון של מסד פגום שקדם להחלה', () {
    const recovery = OfflineLibraryDbRecoveryService();

    Future<void> abortAfterBeginApply({
      required bool markerBefore,
      required bool failSecondRename,
    }) async {
      final compressedPath = writeCompressed(
        'seforim.db.zst',
        pseudoRandomBytes(32 * 1024),
      );
      File(dbPath).writeAsStringSync('OLD DB');
      if (markerBefore) {
        File('$dbPath.applying').writeAsStringSync('{"fromVersion":4}');
      }
      applier = LibraryUpdateApplier(
        processGuard: failSecondRename
            ? const _FakeGuard(false)
            : _RunningAfterGuard(1),
        verifyExtractedDb: (newDbPath, expectedVersion, {onStage}) async {
          if (failSecondRename) File(newDbPath).deleteSync();
        },
      );

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          failSecondRename
              ? isA<FileSystemException>()
              : isA<OtzariaIsRunningException>(),
        ),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File('$dbPath.old').existsSync(), isFalse);
      expect(File('$dbPath.new').existsSync(), isFalse);
    }

    for (final failSecondRename in [false, true]) {
      final abort = failSecondRename ? 'rename שני שנכשל' : 'אוצריא שנפתחה';

      test('$abort אינו מוחק סימון שהיה קיים לפני ההחלה', () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }

        await abortAfterBeginApply(
          markerBefore: true,
          failSecondRename: failSecondRename,
        );

        expect(File('$dbPath.applying').existsSync(), isTrue);
        expect(
          (await recovery.recoverIfNeeded(dbPath)).action,
          RecoveryAction.interrupted,
        );
      });

      test('$abort מוחק סימון שההחלה עצמה כתבה', () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }

        await abortAfterBeginApply(
          markerBefore: false,
          failSecondRename: failSecondRename,
        );

        expect(File('$dbPath.applying').existsSync(), isFalse);
      });
    }
  });

  group('applyFullDownload — אימות לפני ההחלפה', () {
    test('גרסה שאינה תואמת נעצרת וה-DB הישן נשאר במקומו', () async {
      if (bindings == null) {
        applier = LibraryUpdateApplier(processGuard: const _FakeGuard(false));
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      // האימות קורא 4 בעוד התוכנית מבטיחה 5 — "המסד שהורד אינו מה שהובטח".
      // האימות קודם להחלפה, ולכן ה-DB החי כלל לא נגע.
      applier = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        verifyExtractedDb: _fakeVerifier(4),
      );
      final compressedPath = writeCompressed(
        'seforim.db.zst',
        pseudoRandomBytes(64 * 1024),
      );
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.versionMismatchAfterWrite(4, 5),
          ),
        ),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File('$dbPath.backup').existsSync(), isFalse);
      expect(File('$dbPath.applying').existsSync(), isFalse);
      // הכשל מגיע לפני ההחלפה, ולכן שני הזמניים כבר נוקו כאן.
      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File('$dbPath.download.zst').existsSync(), isFalse);
    });

    test('תוכנית בלי גרסת יעד מדלגת על האימות', () async {
      if (bindings == null) {
        applier = LibraryUpdateApplier(processGuard: const _FakeGuard(false));
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      applier = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        verifyExtractedDb: _fakeVerifier(1),
      );
      final payload = pseudoRandomBytes(4096);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      File(dbPath).writeAsStringSync('OLD DB');

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath, targetVersion: null),
        dbPath: dbPath,
      );

      expect(File(dbPath).readAsBytesSync(), payload);
    });

    test('ביטול אחרי האימות מוחק את ה-.new ואת ה-DB החי נשאר', () async {
      var cancelled = false;
      applier = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        verifyExtractedDb: (path, version, {onStage}) async {
          cancelled = true;
        },
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) async {
              File(destPath).writeAsBytesSync(Uint8List(64));
              return true;
            },
      );
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List(8));
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<LibraryApplyException>()),
      );

      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      expect(File(compressedPath).existsSync(), isTrue);
    });

    test('בלי ספריית zstd לזרימה ה-DB המלא אינו מחולץ בזיכרון', () async {
      var memoryCalls = 0;
      applier = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        decompress: (_) async {
          memoryCalls++;
          return Uint8List(64);
        },
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) async => false,
      );
      final compressedPath = p.join(tempDir.path, 'seforim.db.zst');
      File(compressedPath).writeAsBytesSync(Uint8List(8));
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.fullDbNeedsNativeZstd,
          ),
        ),
      );

      expect(memoryCalls, 0);
      expect(File('$dbPath.new').existsSync(), isFalse);
      expect(File(dbPath).readAsStringSync(), 'OLD DB');
    });

    test('הודעת החריג מוצגת כפי שהיא, בלי שם המחלקה באנגלית', () {
      expect(const LibraryApplyException('שגיאה').toString(), 'שגיאה');
    });
  });

  // האימות האמיתי (בלי הזרקה): `PRAGMA quick_check` + גרסה, כמו
  // `LibraryUpdateRepository._verifyFullDb` באוצריא.
  group('applyFullDownload — האימות האמיתי לפני ההחלפה', () {
    Uint8List buildRealDb(int dbVersion) =>
        buildVersionOnlyDb(tempDir.path, dbVersion);

    test('מסד תקין בגרסה הצפויה עובר ומוחלף', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final payload = buildRealDb(5);
      final compressedPath = writeCompressed('seforim.db.zst', payload);
      File(dbPath).writeAsStringSync('OLD DB');

      await applier.applyFullDownload(
        plan: fullPlanFor(compressedPath),
        dbPath: dbPath,
      );

      expect(File(dbPath).readAsBytesSync(), payload);
    });

    test('קובץ שאינו מסד sqlite נעצר ב-quick_check וה-DB החי נשאר', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final compressedPath = writeCompressed(
        'seforim.db.zst',
        pseudoRandomBytes(64 * 1024),
      );
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(anything),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
      // האימות קודם להחלפה, ולכן לא נוצרו כלל סימון/גיבוי.
      expect(File('$dbPath.applying').existsSync(), isFalse);
      expect(File('$dbPath.backup').existsSync(), isFalse);
      expect(File('$dbPath.new').existsSync(), isFalse);
    });

    test('מסד תקין בגרסה שאינה הצפויה נדחה לפני ההחלפה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }

      final compressedPath = writeCompressed('seforim.db.zst', buildRealDb(4));
      File(dbPath).writeAsStringSync('OLD DB');

      await expectLater(
        applier.applyFullDownload(
          plan: fullPlanFor(compressedPath),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.versionMismatchAfterWrite(4, 5),
          ),
        ),
      );

      expect(File(dbPath).readAsStringSync(), 'OLD DB');
    });
  });

  // אימות ה-hash רץ פעם אחת, בצעד האחרון — הוא מוכיח את כל השרשרת. כאן
  // נבדק גם מה שמונע ממסד שנקטע להישאר לא-מאומת בשקט: סימון + `verifyFromHash`
  // בהחלה הבאה.
  group('applyDelta — אימות אחד בסוף השרשרת', () {
    const recovery = OfflineLibraryDbRecoveryService();
    const hasher = LogicalContentHasher();

    String buildDb(
      String path, {
      required int version,
      required List<List> rows,
    }) => writeSchema2Db(path, version: version, rows: rows);

    // סדר סכמה-2, כמו ה-manifests שכאן — ולא ברירת המחדל של ה-hasher
    // (סכמה 4/5), שאותה ה-applier לא היה בוחר עבורם.
    String hashOf(String path) {
      final db = sqlite3.sqlite3.open(path, mode: sqlite3.OpenMode.readOnly);
      try {
        return hasher.compute(
          db,
          tableOrder: kHashTableOrderSchema2,
          rowOrder: null,
        );
      } finally {
        db.close();
      }
    }

    PatchEdge buildEdge({
      required int from,
      required int to,
      required List<List> upsertRows,
      required String fromHash,
      required String toHash,
      String? urlOverride,
      int toSchemaVersion = 2,
      String? sha256Override,
      String? uncompressedSha256Override,
      int? uncompressedSizeOverride,
    }) => buildSchema2PatchEdge(
      bindings!,
      tempDir.path,
      from: from,
      to: to,
      upsertRows: upsertRows,
      fromHash: fromHash,
      toHash: toHash,
      urlOverride: urlOverride,
      toSchemaVersion: toSchemaVersion,
      sha256Override: sha256Override,
      uncompressedSha256Override: uncompressedSha256Override,
      uncompressedSizeOverride: uncompressedSizeOverride,
    );

    /// שלושת מצבי ה-DB בשרשרת 1→2→3, וה-hashes שלהם.
    ({String h1, String h2, String h3}) buildChainHashes() {
      final v1 = buildDb(
        p.join(tempDir.path, 'expect1.db'),
        version: 1,
        rows: [
          [1, 'aleph'],
        ],
      );
      final v2 = buildDb(
        p.join(tempDir.path, 'expect2.db'),
        version: 2,
        rows: [
          [1, 'aleph'],
          [2, 'bet'],
        ],
      );
      final v3 = buildDb(
        p.join(tempDir.path, 'expect3.db'),
        version: 3,
        rows: [
          [1, 'aleph'],
          [2, 'bet'],
          [3, 'gimel'],
        ],
      );
      return (h1: hashOf(v1), h2: hashOf(v2), h3: hashOf(v3));
    }

    /// אוסף את תת-השלבים שדווחו, לפי אינדקס הצעד.
    Map<int, List<String>> stagesRecorder(List<LibraryApplyProgress> log) {
      final byStep = <int, List<String>>{};
      for (final p in log) {
        final stage = p.patchStage;
        if (stage == null) continue;
        (byStep[p.stepIndex ?? 0] ??= []).add(stage);
      }
      return byStep;
    }

    setUp(() {
      if (bindings == null) return;
      buildDb(
        dbPath,
        version: 1,
        rows: [
          [1, 'aleph'],
        ],
      );
    });

    test('שני צעדים → verifyToHash רק באחרון, והמסד מגיע ליעד', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final log = <LibraryApplyProgress>[];

      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 1,
          targetVersion: 3,
          steps: [
            buildEdge(
              from: 1,
              to: 2,
              upsertRows: [
                [2, 'bet'],
              ],
              fromHash: h.h1,
              toHash: h.h2,
            ),
            buildEdge(
              from: 2,
              to: 3,
              upsertRows: [
                [3, 'gimel'],
              ],
              fromHash: h.h2,
              toHash: h.h3,
            ),
          ],
        ),
        dbPath: dbPath,
        onProgress: log.add,
      );

      final stages = stagesRecorder(log);
      expect(
        stages[1],
        isNot(contains('verifyToHash')),
        reason: 'הצעד הראשון אינו מאמת',
      );
      expect(
        stages[2],
        contains('verifyToHash'),
        reason: 'הצעד האחרון כן מאמת',
      );
      expect(stages[1], isNot(contains('verifyFromHash')));

      // ה-hash של הצעד האחרון תואם ⇒ כל השרשרת נכונה.
      expect(hashOf(dbPath), h.h3);
      expect(recovery.unverifiedVersion(dbPath), isNull);
    });

    test('כשל בדיווח אחרי commit משאיר סימון של הצעד שלא אומת', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 3,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
              ),
              buildEdge(
                from: 2,
                to: 3,
                upsertRows: [
                  [3, 'gimel'],
                ],
                fromHash: h.h2,
                toHash: h.h3,
              ),
            ],
          ),
          dbPath: dbPath,
          onStepApplied: (books, version) =>
              throw StateError('callback failed'),
        ),
        throwsStateError,
      );
      expect(hashOf(dbPath), h.h2);
      expect(recovery.unverifiedVersion(dbPath), 2);
    });

    test('כשל בשמירת סימון עוצר לפני שינוי המסד', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      Directory(recovery.unverifiedMarkerPathFor(dbPath)).createSync();
      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 3,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
              ),
              buildEdge(
                from: 2,
                to: 3,
                upsertRows: [
                  [3, 'gimel'],
                ],
                fromHash: h.h2,
                toHash: h.h3,
              ),
            ],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(hashOf(dbPath), h.h1);
    });

    test('כשל בכתיבת סימון ההחלה מוחק את ה-patch שחולץ', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      Directory(recovery.markerPathFor(dbPath)).createSync();
      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
              ),
            ],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<FileSystemException>()),
      );
      final tmpDir = Directory(recovery.patchTmpDirFor(dbPath));
      final leftovers = tmpDir.existsSync()
          ? tmpDir.listSync().where((e) => e.path.endsWith('.db')).toList()
          : const <FileSystemEntity>[];
      expect(leftovers, isEmpty);
      expect(hashOf(dbPath), h.h1);
    });

    test('סימון פגום אינו פוטר מאימות המקור', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      File(recovery.unverifiedMarkerPathFor(dbPath)).writeAsStringSync('{');
      final log = <LibraryApplyProgress>[];
      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 1,
          targetVersion: 2,
          steps: [
            buildEdge(
              from: 1,
              to: 2,
              upsertRows: [
                [2, 'bet'],
              ],
              fromHash: h.h1,
              toHash: h.h2,
            ),
          ],
        ),
        dbPath: dbPath,
        onProgress: log.add,
      );
      expect(stagesRecorder(log)[1], contains('verifyFromHash'));
      expect(recovery.unverifiedVersion(dbPath), isNull);
    });

    test('סימון שנכתב לפני rollback מחייב אימות גם בגרסה שונה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      recovery.markUnverified(dbPath, 2);
      final log = <LibraryApplyProgress>[];
      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 1,
          targetVersion: 2,
          steps: [
            buildEdge(
              from: 1,
              to: 2,
              upsertRows: [
                [2, 'bet'],
              ],
              fromHash: h.h1,
              toHash: h.h2,
            ),
          ],
        ),
        dbPath: dbPath,
        onProgress: log.add,
      );
      expect(stagesRecorder(log)[1], contains('verifyFromHash'));
      expect(recovery.unverifiedVersion(dbPath), isNull);
    });

    test('צעד אחד — מאמת כמו קודם, בלי סימון', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final log = <LibraryApplyProgress>[];

      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 1,
          targetVersion: 2,
          steps: [
            buildEdge(
              from: 1,
              to: 2,
              upsertRows: [
                [2, 'bet'],
              ],
              fromHash: h.h1,
              toHash: h.h2,
            ),
          ],
        ),
        dbPath: dbPath,
        onProgress: log.add,
      );

      expect(stagesRecorder(log)[1], contains('verifyToHash'));
      expect(recovery.unverifiedVersion(dbPath), isNull);
    });

    test(
      'שרשרת שנקטעה מסמנת את המסד כלא-מאומת, וההחלה הבאה מאמתת אותו',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();

        // הצעד השני מצביע על קובץ שאינו קיים — הראשון מוחל, השני נכשל.
        await expectLater(
          applier.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: 3,
              steps: [
                buildEdge(
                  from: 1,
                  to: 2,
                  upsertRows: [
                    [2, 'bet'],
                  ],
                  fromHash: h.h1,
                  toHash: h.h2,
                ),
                buildEdge(
                  from: 2,
                  to: 3,
                  upsertRows: [
                    [3, 'gimel'],
                  ],
                  fromHash: h.h2,
                  toHash: h.h3,
                  urlOverride: p.join(tempDir.path, 'missing.db.zst'),
                ),
              ],
            ),
            dbPath: dbPath,
          ),
          throwsA(anything),
        );

        // הצעד הראשון הוחל אך לא אומת — וזה מתועד.
        expect(recovery.unverifiedVersion(dbPath), 2);

        // ההחלה הבאה מתחילה מאותה גרסה ⇒ מאמתת את המסד לפני שהיא בונה עליו.
        final log = <LibraryApplyProgress>[];
        await applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 2,
            targetVersion: 3,
            steps: [
              buildEdge(
                from: 2,
                to: 3,
                upsertRows: [
                  [3, 'gimel'],
                ],
                fromHash: h.h2,
                toHash: h.h3,
              ),
            ],
          ),
          dbPath: dbPath,
          onProgress: log.add,
        );

        expect(stagesRecorder(log)[1], contains('verifyFromHash'));
        expect(hashOf(dbPath), h.h3);
        expect(recovery.unverifiedVersion(dbPath), isNull);
      },
    );

    test(
      'מסד שסומן כלא-מאומת ותוכנו שגוי נדחה לפני שממשיכים לבנות עליו',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();

        // מסד בגרסה 2, אבל עם תוכן שאינו מה ש-h2 מתאר — בדיוק המצב שהסימון
        // קיים בשבילו. בלי `verifyFromHash` היינו בונים עליו בשקט.
        buildDb(
          p.join(tempDir.path, 'tampered.db'),
          version: 2,
          rows: [
            [1, 'aleph'],
            [2, 'WRONG'],
          ],
        );
        File(p.join(tempDir.path, 'tampered.db')).copySync(dbPath);
        recovery.markUnverified(dbPath, 2);

        await expectLater(
          applier.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 2,
              targetVersion: 3,
              steps: [
                buildEdge(
                  from: 2,
                  to: 3,
                  upsertRows: [
                    [3, 'gimel'],
                  ],
                  fromHash: h.h2,
                  toHash: h.h3,
                ),
              ],
            ),
            dbPath: dbPath,
          ),
          throwsA(
            isA<PatchApplyException>().having(
              (e) => e.message,
              'message',
              AppL10n
                  .strings
                  .libraryDomain
                  .contentHashMismatchNeedsFullDownload,
            ),
          ),
        );
      },
    );

    // הדיווח פר-צעד הוא מה שמאפשר לקורא לרשום שרשרת שנקטעה באמצע לפי הגרסה
    // שהושגה בפועל. בלעדיו נרשמה גרסת המסד המלא, והמסד היה בגרסה אחרת.
    test(
      'onStepApplied מדווח על כל צעד שהוחל, לפי סדרו ועם הגרסה שהושגה',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();
        final reported = <(Set<int>, int)>[];

        final booksTouched = await applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 3,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
              ),
              buildEdge(
                from: 2,
                to: 3,
                upsertRows: [
                  [3, 'gimel'],
                ],
                fromHash: h.h2,
                toHash: h.h3,
              ),
            ],
          ),
          dbPath: dbPath,
          onStepApplied: (books, version) => reported.add((books, version)),
        );

        // צעד אחד = דיווח אחד, בסדר השרשרת, עם הגרסה שאותו צעד הגיע אליה.
        expect(reported.map((r) => r.$2).toList(), [2, 3]);
        // מה שהקורא מצטבר מהדיווחים הוא בדיוק מה שההחלה מחזירה בסופה.
        expect(reported.expand((r) => r.$1).toSet(), booksTouched);
      },
    );

    test(
      'צעד שנכשל אינו מדווח — הדיווח האחרון הוא הגרסה שהמסד הגיע אליה',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();
        final reported = <(Set<int>, int)>[];

        await expectLater(
          applier.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: 3,
              steps: [
                buildEdge(
                  from: 1,
                  to: 2,
                  upsertRows: [
                    [2, 'bet'],
                  ],
                  fromHash: h.h1,
                  toHash: h.h2,
                ),
                // בדיוק v26 של SeforimLibrary: סכמת יעד שהמחיל אינו יודע להחיל.
                buildEdge(
                  from: 2,
                  to: 3,
                  upsertRows: [
                    [3, 'gimel'],
                  ],
                  fromHash: h.h2,
                  toHash: h.h3,
                  toSchemaVersion: kSupportedDbSchemaVersion + 1,
                ),
              ],
            ),
            dbPath: dbPath,
            onStepApplied: (books, version) => reported.add((books, version)),
          ),
          throwsA(isA<PatchApplyException>()),
        );

        // הצעד הראשון דווח, הנכשל לא — ולכן 2 היא הגרסה שמותר לרשום.
        expect(reported.map((r) => r.$2).toList(), [2]);
        expect(recovery.unverifiedVersion(dbPath), 2);
      },
    );

    test('patch ממראה מקומית מחולץ בזרימה, קובץ-לקובץ, ומגיע ליעד', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      // Compressed size must exceed the 2MiB read buffer to get several reads.
      final big = pseudoRandomBytes(
        3 * 1024 * 1024,
      ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final expected = buildDb(
        p.join(tempDir.path, 'expect-big.db'),
        version: 2,
        rows: [
          [1, 'aleph'],
          [2, big],
        ],
      );
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, big],
        ],
        fromHash: h.h1,
        toHash: hashOf(expected),
      );
      final log = <LibraryApplyProgress>[];

      await applier.applyDelta(
        plan: LibraryUpdatePlan.delta(
          localVersion: 1,
          targetVersion: 2,
          steps: [edge],
        ),
        dbPath: dbPath,
        onProgress: log.add,
      );

      final reads = log
          .where((e) => e.stage == LibraryApplyStage.downloadingPatch)
          .toList();
      expect(reads.length, greaterThan(1));
      expect(reads.last.bytesDone, edge.manifest.patchFiles.first.size);
      expect(hashOf(dbPath), hashOf(expected));
    });

    test('patch מקומי שה-sha256 המחולץ שלו שגוי נדחה, והמחולץ נמחק', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final tmpDir = p.join(p.dirname(dbPath), '.seforim-update-tmp');

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
                uncompressedSha256Override: '0' * 64,
              ),
            ],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<PatchDownloadException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.checksumMismatch(
              AppL10n.strings.libraryDomain.extractedFileHashLabel,
            ),
          ),
        ),
      );

      expect(File(p.join(tmpDir, 'patch_1-2.db')).existsSync(), isFalse);
      expect(hashOf(dbPath), h.h1);
    });

    test('patch מקומי בגודל שאינו כמובטח נדחה לפני החילוץ', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
      );
      final zst = edge.patchFileUrls.values.single;
      File(zst).writeAsBytesSync([0], mode: FileMode.append);

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<PatchDownloadException>()),
      );

      expect(
        File(
          p.join(p.dirname(dbPath), '.seforim-update-tmp', 'patch_1-2.db'),
        ).existsSync(),
        isFalse,
      );
      expect(hashOf(dbPath), h.h1);
    });

    test('patch מקומי שה-sha256 הדחוס שלו שגוי נדחה, והמחולץ נמחק', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
        sha256Override: 'f' * 64,
      );
      final source = edge.patchFileUrls.values.single;
      final sidecar = File(PatchDownloader.resumeSidecarPath(source))
        ..writeAsStringSync('token\netag\nverified');

      await expectLater(
        applier.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<PatchDownloadException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.localFileHashMismatch(source),
          ),
        ),
      );

      expect(
        File(
          p.join(p.dirname(dbPath), '.seforim-update-tmp', 'patch_1-2.db'),
        ).existsSync(),
        isFalse,
      );
      expect(hashOf(dbPath), h.h1);
      expect(File(source).existsSync(), isFalse);
      expect(sidecar.existsSync(), isFalse);
    });

    test('קריאה אחת שגויה של patch תקין בכונן: הקובץ והסימון נשארים', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
      );
      final source = edge.patchFileUrls.values.single;
      final sidecar = File(PatchDownloader.resumeSidecarPath(source))
        ..writeAsStringSync('token\netag\nverified');
      final flaky = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) async {
              onSourceDigest?.call('f' * 64);
              return true;
            },
      );
      addTearDown(flaky.dispose);

      await expectLater(
        flaky.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<PatchDownloadException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.localFileHashMismatch(source),
          ),
        ),
      );
      expect(File(source).existsSync(), isTrue);
      expect(sidecar.existsSync(), isTrue);
    });

    test(
      'patch מקומי שנפגם בכונן (issue #127) — הודעה ברורה ובלי סימון אימות',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();
        final edge = buildEdge(
          from: 1,
          to: 2,
          upsertRows: [
            [2, 'bet'],
          ],
          fromHash: h.h1,
          toHash: h.h2,
        );
        final source = edge.patchFileUrls.values.single;
        // אשכול שנדרס: אותו גודל, תוכן אחר מהבייט הרביעי ואילך.
        final bytes = File(source).readAsBytesSync();
        bytes.fillRange(4, bytes.length, 0x5A);
        File(source).writeAsBytesSync(bytes);
        final sidecar = File(PatchDownloader.resumeSidecarPath(source))
          ..writeAsStringSync('token\netag\nverified');

        await expectLater(
          applier.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: 2,
              steps: [edge],
            ),
            dbPath: dbPath,
          ),
          throwsA(
            isA<PatchDownloadException>().having(
              (e) => e.message,
              'message',
              AppL10n.strings.libraryDomain.localFileHashMismatch(source),
            ),
          ),
        );

        expect(hashOf(dbPath), h.h1);
        expect(File(source).existsSync(), isFalse);
        expect(sidecar.existsSync(), isFalse);
      },
    );

    test(
      'patch מקומי שמתנפח מעבר ל-uncompressedSize נעצר בתקרה ונדחה',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();
        const limit = 1024;
        final strings = AppL10n.strings.libraryDomain;
        final edge = buildEdge(
          from: 1,
          to: 2,
          upsertRows: [
            [2, 'bet'],
          ],
          fromHash: h.h1,
          toHash: h.h2,
          uncompressedSizeOverride: limit,
        );
        final sidecar = File(
          PatchDownloader.resumeSidecarPath(edge.patchFileUrls.values.single),
        )..writeAsStringSync('token\netag\nverified');

        await expectLater(
          applier.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: 2,
              steps: [edge],
            ),
            dbPath: dbPath,
          ),
          throwsA(
            isA<PatchDownloadException>().having(
              (e) => e.message,
              'message',
              strings.checksumMismatchDetailed(
                strings.extractedFileSizeLabel,
                '$limit',
                '> $limit',
              ),
            ),
          ),
        );

        expect(
          File(
            p.join(p.dirname(dbPath), '.seforim-update-tmp', 'patch_1-2.db'),
          ).existsSync(),
          isFalse,
        );
        expect(hashOf(dbPath), h.h1);
        expect(sidecar.existsSync(), isFalse);
        expect(File(edge.patchFileUrls.values.single).existsSync(), isTrue);
      },
    );

    test('כשל משאבים של zstd בפאץ\' מקומי אינו "קובץ פגום"', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
      );
      final sidecar = File(
        PatchDownloader.resumeSidecarPath(edge.patchFileUrls.values.single),
      )..writeAsStringSync('token\netag\nverified');
      final failing = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) async => throw ZstdResourceException(
              AppL10n.strings.libraryDomain.zstdContextCreationFailed,
            ),
      );
      addTearDown(failing.dispose);

      await expectLater(
        failing.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(isA<ZstdResourceException>()),
      );
      expect(sidecar.existsSync(), isTrue);
      expect(hashOf(dbPath), h.h1);
    });

    test('ביטול בזמן חילוץ patch מקומי מדווח כביטול, והמחולץ נמחק', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final extracted = p.join(
        p.dirname(dbPath),
        '.seforim-update-tmp',
        'patch_1-2.db',
      );
      var cancelled = false;
      var streamCalls = 0;
      final cancelling = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        streamFile:
            (
              sourcePath,
              destPath, {
              onProgress,
              onOutputProgress,
              onSourceDigest,
              onOutputDigest,
              isCancelled,
              maxOutputBytes,
            }) {
              streamCalls++;
              cancelled = true;
              return ZstdFileDecompressor.decompressFileToFile(
                sourcePath,
                destPath,
                onProgress: onProgress,
                onSourceDigest: onSourceDigest,
                onOutputDigest: onOutputDigest,
                isCancelled: isCancelled,
                maxOutputBytes: maxOutputBytes,
              );
            },
      );
      addTearDown(cancelling.dispose);

      await expectLater(
        cancelling.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [
              buildEdge(
                from: 1,
                to: 2,
                upsertRows: [
                  [2, 'bet'],
                ],
                fromHash: h.h1,
                toHash: h.h2,
              ),
            ],
          ),
          dbPath: dbPath,
          isCancelled: () => cancelled,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.updateCancelled,
          ),
        ),
      );

      expect(streamCalls, 1);
      expect(File(extracted).existsSync(), isFalse);
      expect(hashOf(dbPath), h.h1);
    });

    test(
      'בלי ספריית zstd לזרימה (streamed == false) ה-patch אינו מחולץ בזיכרון',
      () async {
        if (bindings == null) {
          markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
          return;
        }
        final h = buildChainHashes();
        final edge = buildEdge(
          from: 1,
          to: 2,
          upsertRows: [
            [2, 'bet'],
          ],
          fromHash: h.h1,
          toHash: h.h2,
        );
        var streamCalls = 0;
        var memoryCalls = 0;
        final fallback = LibraryUpdateApplier(
          processGuard: const _FakeGuard(false),
          streamFile:
              (
                sourcePath,
                destPath, {
                onProgress,
                onOutputProgress,
                onSourceDigest,
                onOutputDigest,
                isCancelled,
                maxOutputBytes,
              }) async {
                streamCalls++;
                return false;
              },
          decompress: (_) async {
            memoryCalls++;
            return null;
          },
        );
        addTearDown(fallback.dispose);

        await expectLater(
          fallback.applyDelta(
            plan: LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: 2,
              steps: [edge],
            ),
            dbPath: dbPath,
          ),
          throwsA(
            isA<LibraryApplyException>().having(
              (e) => e.message,
              'message',
              AppL10n.strings.libraryDomain.patchNeedsNativeZstd,
            ),
          ),
        );

        expect(streamCalls, 1);
        expect(memoryCalls, 0);
        expect(hashOf(dbPath), h.h1);
        expect(File('$dbPath.applying').existsSync(), isFalse);
      },
    );

    test('חוסר מקום ידוע עוצר את צעד הדלתא לפני החילוץ וההחלה', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
      );
      final probed = <String>[];
      final tight = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        freeBytesFor: (path) {
          probed.add(path);
          return 1 << 20;
        },
      );
      addTearDown(tight.dispose);
      final uncompressed = edge.manifest.patchFiles.first.uncompressedSize;

      await expectLater(
        tight.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.notEnoughDiskSpace(
              p.dirname(dbPath),
              DiskSpaceProbe.formatBytes(
                File(dbPath).lengthSync() + 2 * uncompressed,
              ),
              DiskSpaceProbe.formatBytes(1 << 20),
            ),
          ),
        ),
      );

      expect(probed, [p.dirname(dbPath)]);
      expect(hashOf(dbPath), h.h1);
      expect(File('$dbPath.applying').existsSync(), isFalse);
      final tmp = Directory(recovery.patchTmpDirFor(dbPath));
      expect(
        tmp.existsSync() ? tmp.listSync().whereType<File>() : const <File>[],
        isEmpty,
      );
    });

    test('מסד שיחצה 4GiB על FAT32 נעצר לפני צעד הדלתא', () async {
      if (bindings == null) {
        markTestSkipped('אין ספריית zstd לטעינה בסביבה הזו');
        return;
      }
      final h = buildChainHashes();
      final edge = buildEdge(
        from: 1,
        to: 2,
        upsertRows: [
          [2, 'bet'],
        ],
        fromHash: h.h1,
        toHash: h.h2,
        uncompressedSizeOverride: DiskSpaceProbe.fatMaxFileBytes,
      );
      final fat = LibraryUpdateApplier(
        processGuard: const _FakeGuard(false),
        freeBytesFor: (_) => null,
        isFatVolume: (_) => true,
      );
      addTearDown(fat.dispose);

      await expectLater(
        fat.applyDelta(
          plan: LibraryUpdatePlan.delta(
            localVersion: 1,
            targetVersion: 2,
            steps: [edge],
          ),
          dbPath: dbPath,
        ),
        throwsA(
          isA<LibraryApplyException>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.libraryDomain.fileTooLargeForVolume(
              p.dirname(dbPath),
            ),
          ),
        ),
      );

      expect(hashOf(dbPath), h.h1);
      expect(File('$dbPath.applying').existsSync(), isFalse);
    });
  });
}

/// שולח את הארגומנטים של ההחלה ל-isolate ומחזיר אותם — פונקציית top-level
/// **בנפרד** מגוף הבדיקה, בדיוק כמו `_isolateApplyPatch`: frame לקסיקלי משלה,
/// כדי שלא תשתף Context עם סוגרים אחרים בבדיקה.
Future<(String, String, DeltaManifest, AppLanguage)> _roundTripThroughIsolate(
  (String, String, DeltaManifest, AppLanguage) args,
) {
  return Isolate.run(() => _echo(args));
}

(String, String, DeltaManifest, AppLanguage) _echo(
  (String, String, DeltaManifest, AppLanguage) args,
) => args;

/// קורא מחרוזת מתורגמת בתוך isolate, עם או בלי הצבת השפה בכניסה.
Future<String> _mirrorMissingInIsolate(AppLanguage? language) {
  return Isolate.run(() => _readMirrorMissing(language));
}

String _readMirrorMissing(AppLanguage? language) {
  if (language != null) AppL10n.use(language);
  return AppL10n.strings.libraryDomain.mirrorMissing;
}

DeltaManifest _manifest() => const DeltaManifest(
  fromVersion: 4,
  toVersion: 5,
  fromSchemaVersion: 1,
  toSchemaVersion: 1,
  fromContentHash:
      '0000000000000000000000000000000000000000000000000000000000000001',
  toContentHash:
      '0000000000000000000000000000000000000000000000000000000000000002',
  patchFiles: [
    PatchFileEntry(
      file: 'patch-v4-v5.db.zst',
      compression: 'zstd',
      sha256:
          '0000000000000000000000000000000000000000000000000000000000000003',
      size: 128,
      uncompressedSha256:
          '0000000000000000000000000000000000000000000000000000000000000004',
      uncompressedSize: 512,
    ),
  ],
);

PatchEdge _edge() => PatchEdge(
  manifest: _manifest(),
  patchFileUrls: const {'patch-v4-v5.db.zst': 'patch-v4-v5.db.zst'},
  manifestUrl: 'manifest.json',
);

/// גרסת "אוצריא רצה?" קבועה — הבדיקה לא אמורה להיות תלויה במה שפתוח על
/// מכונת המפתח.
class _FakeGuard extends OtzariaProcessGuard {
  const _FakeGuard(this.running);

  final bool running;

  @override
  Future<bool> isAnyRunning(List<String> processNames) async => running;

  @override
  Future<bool> isRunning(String processName) async => running;
}

class _RunningAfterGuard extends OtzariaProcessGuard {
  _RunningAfterGuard(this.cleanChecks);

  int cleanChecks;

  @override
  Future<bool> isAnyRunning(List<String> processNames) async =>
      cleanChecks-- <= 0;

  @override
  Future<bool> isRunning(String processName) async => cleanChecks-- <= 0;
}

/// קורא גרסה שמחזיר ערך קבוע — כדי לבדוק את מסלול האימות/השחזור בלי לייצר
/// מסד SQLite אמיתי בכל בדיקה.
/// מדמה את אימות המסד המחולץ: המטענים בבדיקות הם בייטים אקראיים ולא מסד
/// sqlite, ולכן ה-`quick_check` האמיתי לא רלוונטי כאן. [version] הוא מה
/// שהאימות "קורא" מהמסד — שונה מהיעד ⇒ כשל, בדיוק כמו במימוש האמיתי.
ExtractedDbVerifier _fakeVerifier(int version) {
  return (newDbPath, expectedVersion, {onStage}) async {
    onStage?.call('dbIntegrity');
    if (expectedVersion != null && version != expectedVersion) {
      throw LibraryApplyException(
        AppL10n.strings.libraryDomain.versionMismatchAfterWrite(
          version,
          expectedVersion,
        ),
      );
    }
  };
}
