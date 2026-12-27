import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/drive_notice.dart';
import 'package:launcher_app/src/controllers/library_module_controller.dart';
import 'package:launcher_app/src/controllers/otzaria_library_handoff.dart';
import 'package:launcher_app/src/controllers/shell_module_ports.dart';
import 'package:launcher_app/src/screens/library_screen.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/services/library_handoff_store.dart';
import 'package:launcher_app/src/shell/shell_keys.dart';
import 'package:launcher_app/src/widgets/close_otzaria_button.dart';
import 'package:library_manager/library_manager.dart';
import 'package:otzaria_downloads/atomic_write_testing.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart'
    show
        OtzariaUserError,
        LibraryMirrorHandoff,
        LibraryMirrorUpdateReport,
        LibraryMirrorUpdateResult,
        LibraryMirrorWatchEnd;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'test_harness.dart';
import 'test_support.dart';

LibraryMirrorUpdateReport _report(String outcome, {bool final_ = false}) =>
    LibraryMirrorUpdateReport(
      request: 'r',
      outcomeName: outcome,
      isFinal: final_,
      at: DateTime.now().toUtc(),
      message: 'הודעה של אוצריא',
    );

LibraryMirrorUpdateResult _final(String outcome) => LibraryMirrorUpdateResult(
      LibraryMirrorWatchEnd.reported,
      _report(outcome, final_: true),
    );

class _Manager extends LibraryManager {
  _Manager(String dataDir, {this.fresh = false}) : super(dataDir: dataDir);

  final bool fresh;
  int checks = 0;
  Completer<void>? checkGate;
  int applies = 0;
  final List<Map<String, Object?>> recorded = [];
  Object? recordThrows;
  bool dbUnreadable = false;
  bool dbUpdate = true;
  bool indexCurrent = true;
  bool activeDbMatches = true;
  bool preparedDbMatches = true;
  String? probedDataRoot;

  @override
  Future<bool> isActiveOtzariaDb(String dbPath, {String? dataRoot}) async {
    probedDataRoot = dataRoot;
    return activeDbMatches && (dataRoot == null || preparedDbMatches);
  }

  bool otzariaFinishedUpdate = false;
  int target = 2;
  SmartSearchDriveSet? driveSet;
  Set<CompanionAsset> companions = const {};

  Completer<void>? indexGate;
  int indexChecks = 0;

  @override
  Future<bool> ensureMirrorApiIndexCurrent() async {
    indexChecks++;
    await indexGate?.future;
    return indexCurrent;
  }

  @override
  Future<LibraryUpdateCheckResult> checkForUpdate() async {
    checks++;
    await checkGate?.future;
    final done = otzariaFinishedUpdate;
    return LibraryUpdateCheckResult(
      dbPath: '/db/seforim.db',
      isFreshInstall: fresh,
      localVersion: const LocalDbVersion(
        dbVersion: 1,
        schemaVersion: null,
        hasVersionMeta: true,
      ),
      latestVersion: target,
      latestContentTag: 'v$target',
      pendingCompanions: companions,
      semanticStatus: SmartSearchStatus(
        SmartSearchState.notInUse,
        driveSet: driveSet,
      ),
      plan: dbUpdate && !done
          ? LibraryUpdatePlan.delta(
              localVersion: 1,
              targetVersion: target,
              steps: const [],
            )
          : null,
    );
  }

  @override
  Future<int?> recordExternalDbUpdate({
    required String dbPath,
    int? fromVersion,
    int? latestVersion,
    String? latestContentTag,
    void Function(Object error)? onStateWarning,
  }) async {
    if (recordThrows case final error?) throw error;
    recorded.add({
      'dbPath': dbPath,
      'fromVersion': fromVersion,
      'latestVersion': latestVersion,
      'latestContentTag': latestContentTag,
    });
    return dbUnreadable ? null : latestVersion;
  }

  @override
  Future<Set<int>> applyUpdate(
    LibraryUpdateCheckResult check, {
    void Function(LibraryApplyProgress progress)? onProgress,
    void Function(String assetName, Object error)? onCompanionWarning,
    void Function(Object error)? onStateWarning,
    void Function(String dbPath)? onLibraryLocationNotSet,
    void Function(String reason)? onLibraryLocationFailure,
    bool Function()? isCancelled,
    bool useFullDownloadFallback = false,
    void Function(String message)? onLog,
  }) async {
    applies++;
    return const {};
  }
}

class _Otzaria implements OtzariaLibraryHandoffPort {
  _Otzaria(this.dataRoot);

  final String dataRoot;
  bool capable = true;
  Object? capableThrows;
  Object? launchError;
  bool running = false;
  int requests = 0;
  List<LibraryMirrorUpdateReport> reportsToSend = [_report('started')];
  List<String> stagesSeen = [];
  late LibraryModuleController controller;
  LibraryMirrorUpdateResult result = _final('completed');
  Completer<void>? gate;
  Completer<LibraryMirrorUpdateResult>? whileRunning;
  LibraryMirrorUpdateReport? last;
  bool Function()? cancelProbe;
  Object? watchThrows;
  void Function()? onWatch;
  Completer<void>? lastGate;

  @override
  Future<bool> canUpdateLibraryFromMirror() async {
    if (capableThrows case final error?) throw error;
    return capable;
  }

  @override
  Future<LibraryMirrorHandoff> requestLibraryUpdateFromMirror({
    Future<void> Function(LibraryMirrorHandoff handoff)? beforeLaunch,
  }) async {
    final handoff = LibraryMirrorHandoff(
      requestId: 'r${requests + 1}',
      handedOffAt: DateTime.now().toUtc(),
      dataRoot: dataRoot,
    );
    await beforeLaunch?.call(handoff);
    if (launchError case final error?) throw error;
    requests++;
    return handoff;
  }

  @override
  Future<LibraryMirrorUpdateResult> watchLibraryUpdateFromMirror(
    LibraryMirrorHandoff handoff, {
    void Function(LibraryMirrorUpdateReport report)? onReport,
    bool Function()? isCancelled,
    bool whileRunning = false,
  }) async {
    if (whileRunning) {
      return (this.whileRunning ??= Completer()).future;
    }
    cancelProbe = isCancelled;
    if (watchThrows case final error?) throw error;
    onWatch?.call();
    for (final report in reportsToSend) {
      onReport?.call(report);
      stagesSeen.add(controller.stageText ?? '');
    }
    await gate?.future;
    return result;
  }

  @override
  Future<LibraryMirrorUpdateReport?> lastLibraryUpdateReport(
    LibraryMirrorHandoff handoff,
  ) async {
    await lastGate?.future;
    return last;
  }

  @override
  Future<bool> isOtzariaRunningNow() async => running;
}

void main() {
  late Directory tempDir;
  late _Manager manager;
  late _Otzaria otzaria;
  late LibraryModuleController controller;

  LibraryHandoffStore store() => LibraryHandoffStore(tempDir.path);

  // The pending record is real file I/O: an event-queue pump is not enough.
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  Future<void> build({
    bool fresh = false,
    bool dbUpdate = true,
    SmartSearchDriveSet? driveSet,
  }) async {
    manager = _Manager(tempDir.path, fresh: fresh)
      ..dbUpdate = dbUpdate
      ..driveSet = driveSet;
    controller = LibraryModuleController(
      dataDir: tempDir.path,
      manager: manager,
      otzariaHandoff: otzaria,
    );
    otzaria.controller = controller;
    await controller.checkForUpdate();
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('library-handoff-');
    AppLogger.resetForTest();
    await AppLogger.init(tempDir.path);
    otzaria = _Otzaria(tempDir.path);
    await build();
    expect(controller.status, LibraryModuleStatus.updateAvailable);
  });

  tearDown(() async {
    final background = otzaria.whileRunning;
    if (background != null && !background.isCompleted) {
      background.complete(
        const LibraryMirrorUpdateResult(LibraryMirrorWatchEnd.silent),
      );
    }
    controller.dispose();
    await AppLogger.maybeInstance?.flush();
    AppLogger.resetForTest();
    await deleteTempDir(tempDir);
  });

  group('האינדקס של הכונן לפני המסירה', () {
    test('אינדקס שאי אפשר להתאים: המסלול לא זמין והכלי מחיל בעצמו', () async {
      manager.indexCurrent = false;
      expect(await controller.canUpdateViaOtzaria(), isFalse);
      expect(otzaria.requests, 0);
    });

    test('אינדקס שנפל אחרי הבדיקה: הודעה אמיתית, בלי "אוצריא לא נפתחה"',
        () async {
      expect(await controller.canUpdateViaOtzaria(), isTrue);
      manager.indexCurrent = false;
      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(otzaria.requests, 0);
      expect(
        controller.errorMessage,
        AppL10n.strings.libraryDomain.handoffIndexStale,
      );
      expect(controller.isOtzariaUpdating, isFalse);
    });

    test('החלה בו-זמנית בזמן בדיקת האינדקס אינה רצה', () async {
      manager.indexGate = Completer<void>();
      final run = controller.updateViaOtzaria();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.isOtzariaUpdating, isTrue);
      await controller.update();
      expect(manager.applies, 0);
      manager.indexGate!.complete();
      await run;
    });
  });

  testWidgets('אין כפתור סגירה כשאוצריא מעדכנת את הספרייה', (tester) async {
    late Future<LibraryHandoffEnd> run;
    await tester.runAsync(() async {
      otzaria.gate = Completer<void>();
      run = controller.updateViaOtzaria();
      await until(() => otzaria.cancelProbe != null);
    });
    try {
      await pumpScreen(
        tester,
        LibraryScreen(
          library: controller,
          otzariaIsRunning: true,
          isDownloading: false,
          onProcessStateChanged: () async => true,
          onCloseOtzaria: () async => true,
          onRequestReindex: () async {},
          onGoToSettings: () {},
        ),
      );
      expect(find.byType(CloseOtzariaButton), findsNothing);
    } finally {
      await tester.runAsync(() async {
        otzaria.gate!.complete();
        await run;
      });
    }
  });

  group('מתי המסלול זמין', () {
    test('עדכון מסד קיים ויכולת — כן', () async {
      expect(await controller.canUpdateViaOtzaria(), isTrue);
    });

    test('מסד אחר מזה שאוצריא משתמשת בו נשאר להחלה בכלי', () async {
      manager.activeDbMatches = false;
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });

    test('בלי יכולת באוצריא או בכונן — לא', () async {
      otzaria.capable = false;
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });

    test('התקנה ראשונה — לא: המיקום והרישום בידי הכלי', () async {
      controller.dispose();
      await build(fresh: true);
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });

    test('רק נלווים (המסד מעודכן) — לא', () async {
      controller.dispose();
      await build(dbUpdate: false);
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });

    test('בלי ההזרקה (כמו לפני המסלול) — לא', () async {
      controller.dispose();
      controller = LibraryModuleController(
        dataDir: tempDir.path,
        manager: manager,
      );
      await controller.checkForUpdate();
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });

    test('בדיקת היכולת שזורקת היא "לא"', () async {
      otzaria.capableThrows = StateError('x');
      expect(await controller.canUpdateViaOtzaria(), isFalse);
    });
  });

  group('הרצה', () {
    test('אין בדיקה והתאוששות בזמן שאוצריא מחילה', () async {
      otzaria.gate = Completer<void>();
      final run = controller.updateViaOtzaria();
      await until(() => otzaria.cancelProbe != null);
      final checksBefore = manager.checks;
      await controller.checkForUpdate(fresh: true);
      final checksDuring = manager.checks;
      otzaria.gate!.complete();
      await run;
      expect(checksDuring, checksBefore);
      expect(manager.checks, checksBefore + 1);
    });

    test('בדיקה שכבר התחילה מסתיימת לפני המסירה ונלקח המצב החדש', () async {
      manager.checkGate = Completer<void>();
      final check = controller.checkForUpdate(fresh: true);
      await until(() => manager.checks == 2);
      final run = controller.updateViaOtzaria();
      await pumpEventQueue();
      expect(otzaria.requests, 0);
      manager.target = 3;
      manager.checkGate!.complete();
      await check;
      expect(await run, LibraryHandoffEnd.completed);
      expect(manager.recorded.single['latestVersion'], 3);
    });

    test('מיקום שהשתנה אחרי בדיקת היכולת נבדק שוב לפני ההפעלה', () async {
      expect(await controller.canUpdateViaOtzaria(), isTrue);
      manager.activeDbMatches = false;
      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(otzaria.requests, 0);
      expect(await store().load(), isNull);
    });

    test('זיהוי התקנה אחרת נבדק בשורש שבבקשה המוכנה ולא בנתיב השמור', () async {
      expect(await controller.canUpdateViaOtzaria(), isTrue);
      manager.preparedDbMatches = false;
      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(manager.probedDataRoot, otzaria.dataRoot);
      expect(otzaria.requests, 0);
      expect(await store().load(), isNull);
    });

    test('כשל בשמירת בקשה אינו מאפשר מסירה שאינה שורדת סגירה', () async {
      final original = atomicTempPathFor;
      addTearDown(() => atomicTempPathFor = original);
      atomicTempPathFor = (path) => path.endsWith(LibraryHandoffStore.fileName)
          ? p.join(tempDir.path, 'missing', 'state.tmp')
          : original(path);
      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(otzaria.requests, 0);
      expect(controller.isOtzariaUpdating, isFalse);
      expect(await store().load(), isNull);
    });

    test('בזמן המסירה: דגל, טקסט שלב לפי הדיווח, והחלה כאן אינה רצה', () async {
      otzaria
        ..reportsToSend = [_report('waiting_for_user'), _report('started')]
        ..gate = Completer<void>();

      final run = controller.updateViaOtzaria();
      await until(() => otzaria.stagesSeen.length == 2);

      expect(controller.isOtzariaUpdating, isTrue);
      expect(controller.isApplying, isFalse);
      expect(otzaria.stagesSeen, [
        AppL10n.strings.libraryDomain.handoffWaitingForUser,
        AppL10n.strings.libraryDomain.handoffRunning,
      ]);
      expect(await controller.canUpdateViaOtzaria(), isFalse);
      await controller.update();
      expect(manager.applies, 0);

      otzaria.gate!.complete();
      expect(await run, LibraryHandoffEnd.completed);
      expect(controller.isOtzariaUpdating, isFalse);
      expect(controller.stageText, isNull);
    });

    test('completed: נרשם לפי מה שנמסר, והמצב נבדק מחדש מהמסד', () async {
      manager.otzariaFinishedUpdate = true;
      final checksBefore = manager.checks;

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.completed);

      expect(manager.recorded, [
        {
          'dbPath': '/db/seforim.db',
          'fromVersion': 1,
          'latestVersion': 2,
          'latestContentTag': 'v2',
        },
      ]);
      expect(manager.checks, checksBefore + 1);
      expect(controller.status, LibraryModuleStatus.upToDate);
      expect(manager.applies, 0);
      expect(await store().load(), isNull);
    });

    test('completed_unverified: נרשם כמו completed, ונאמר בנפרד', () async {
      manager.otzariaFinishedUpdate = true;
      otzaria.result = _final('completed_unverified');

      expect(
        await controller.updateViaOtzaria(),
        LibraryHandoffEnd.completedUnverified,
      );

      expect(manager.recorded, hasLength(1));
      expect(await store().load(), isNull);
    });

    test('הבקשה נשמרת בזמן ההמתנה, ונמחקת כשהגיעה שורה סופית', () async {
      otzaria.gate = Completer<void>();
      final run = controller.updateViaOtzaria();
      await until(() => otzaria.cancelProbe != null);

      final pending = await store().load();
      expect(pending?.handoff.requestId, 'r1');
      expect(pending?.dbPath, '/db/seforim.db');
      expect(pending?.fromVersion, 1);
      expect(pending?.latestContentTag, 'v2');

      otzaria.gate!.complete();
      await run;
      expect(await store().load(), isNull);
    });

    test('declined ו-cancelled: ביטול, בלי רישום', () async {
      for (final outcome in ['declined', 'cancelled']) {
        otzaria.result = _final(outcome);
        expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.declined);
      }
      expect(manager.recorded, isEmpty);
    });

    for (final (outcome, text) in [
      ('busy', AppL10n.strings.task.otzariaUpdateBusy),
      ('rejected', AppL10n.strings.task.otzariaUpdateRejected),
      ('blocked', AppL10n.strings.task.otzariaUpdateBlocked),
      ('superseded', AppL10n.strings.task.otzariaUpdateSuperseded),
      ('failed', AppL10n.strings.task.otzariaUpdateFailed),
      ('from_the_future', AppL10n.strings.task.otzariaUpdateFailed),
    ]) {
      test('$outcome: כשל עם הנוסח שלנו ואז של אוצריא', () async {
        otzaria.result = _final(outcome);
        final checksBefore = manager.checks;

        expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);

        expect(controller.errorMessage, '$text\nהודעה של אוצריא');
        expect(manager.recorded, isEmpty);
        expect(manager.checks, checksBefore + 1);
        expect(controller.isOtzariaUpdating, isFalse);
      });
    }

    // אוצריא מתכננת כמו הכלי, אבל אם היא אומרת "מעודכנת" והבדיקה כאן עוד
    // מוצאת עדכון — הצעה חוזרת לאוצריא הייתה לולאה בלי סוף.
    test('up_to_date כשהבדיקה עוד מוצאת עדכון — לא מוסרים שוב את אותו מצב',
        () async {
      otzaria.result = _final('up_to_date');

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.upToDate);

      expect(controller.status, LibraryModuleStatus.updateAvailable);
      expect(await controller.canUpdateViaOtzaria(), isFalse);
      await controller.checkForUpdate(fresh: true);
      expect(await controller.canUpdateViaOtzaria(), isFalse);

      // מצב אחר בכונן — אוצריא מוצעת שוב.
      manager.target = 3;
      await controller.checkForUpdate(fresh: true);
      expect(await controller.canUpdateViaOtzaria(), isTrue);
    });

    test('up_to_date והמסד באמת מעודכן — אין עבודה ואין חסימה', () async {
      otzaria.result = _final('up_to_date');
      manager.otzariaFinishedUpdate = true;

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.upToDate);
      expect(controller.status, LibraryModuleStatus.upToDate);
      expect(manager.recorded, isEmpty);
    });

    for (final end in [
      LibraryMirrorWatchEnd.silent,
      LibraryMirrorWatchEnd.stalled,
      LibraryMirrorWatchEnd.stopped,
    ]) {
      test('${end.name} ואוצריא סגורה: לא ידוע, בלי רישום, והמסד נבדק שוב',
          () async {
        otzaria.result = LibraryMirrorUpdateResult(end);
        final checksBefore = manager.checks;

        expect(
          await controller.updateViaOtzaria(),
          LibraryHandoffEnd.unconfirmed,
        );

        expect(manager.recorded, isEmpty);
        expect(manager.checks, checksBefore + 1);
        expect(controller.isOtzariaUpdating, isFalse);
        expect(await store().load(), isNull);
      });
    }

    // הורדה הייתה עלולה לגזום קבצים שאוצריא קוראת באותו רגע.
    test('"הפסק להמתין" ואוצריא פתוחה — החסימה נשארת עד השורה הסופית',
        () async {
      otzaria
        ..result = LibraryMirrorUpdateResult(
          LibraryMirrorWatchEnd.stopped,
          _report('started'),
        )
        ..running = true;

      expect(
        await controller.updateViaOtzaria(),
        LibraryHandoffEnd.unconfirmed,
      );
      expect(controller.isOtzariaUpdating, isTrue);
      expect(await store().load(), isNotNull);

      otzaria.whileRunning!.complete(_final('completed'));
      await until(() => !controller.isOtzariaUpdating);

      expect(manager.recorded, hasLength(1));
      expect(await store().load(), isNull);
    });

    test('רישום שזורק ברקע אחרי completed — החסימה יורדת בכל זאת', () async {
      otzaria
        ..result = const LibraryMirrorUpdateResult(
          LibraryMirrorWatchEnd.stopped,
        )
        ..running = true;
      manager.recordThrows = StateError('נעול');

      await controller.updateViaOtzaria();
      expect(controller.isOtzariaUpdating, isTrue);

      otzaria.whileRunning!.complete(_final('completed'));
      await until(() => !controller.isOtzariaUpdating);
    });

    test('"הפסק להמתין" ואוצריא נסגרת בלי שורה — החסימה יורדת', () async {
      otzaria
        ..result = const LibraryMirrorUpdateResult(
          LibraryMirrorWatchEnd.stopped,
        )
        ..running = true;

      await controller.updateViaOtzaria();
      expect(controller.isOtzariaUpdating, isTrue);

      otzaria.whileRunning!.complete(
        const LibraryMirrorUpdateResult(LibraryMirrorWatchEnd.silent),
      );
      await until(() => !controller.isOtzariaUpdating);

      expect(manager.recorded, isEmpty);
      expect(await store().load(), isNull);
    });

    group('הכונן אחרי source_released', () {
      Future<LibraryHandoffEnd> startWith(
        List<String> outcomes, {
        bool later = false,
        List<bool>? released,
      }) {
        otzaria
          ..reportsToSend = [for (final o in outcomes) _report(o)]
          ..gate = Completer<void>();
        return controller.updateViaOtzaria(
          laterWorkReadsDrive: later,
          onDriveReleased: released?.add,
        );
      }

      void finish() => otzaria.gate!.complete();

      test('לפני שחרור — "אל תנתק"', () async {
        final end = startWith(['started']);
        await until(() => otzaria.stagesSeen.isNotEmpty);
        expect(controller.driveNotice, DriveNotice.keep);
        finish();
        await end;
      });

      test('אחרי שחרור ובלי עבודה נוספת — אפשר לנתק; הטקסט "מריץ"', () async {
        final released = <bool>[];
        final end = startWith(
          ['started', 'source_released'],
          released: released,
        );
        await until(() => otzaria.stagesSeen.length == 2);
        expect(controller.driveNotice, DriveNotice.disconnectNow);
        expect(otzaria.stagesSeen.last,
            AppL10n.strings.libraryDomain.handoffRunning);
        expect(released, [true]);
        finish();
        await end;
        expect(controller.driveNotice, DriveNotice.keep);
      });

      test('אחרי שחרור ועם עבודה נוספת של הכלי — רק אחרי שהכלי יסיים',
          () async {
        final end = startWith(['source_released'], later: true);
        await until(() => otzaria.stagesSeen.isNotEmpty);
        expect(controller.driveNotice, DriveNotice.keepUntilToolFinishes);
        finish();
        await end;
      });

      test('waiting_for_user אחרי שחרור מחזיר את האזהרה', () async {
        final released = <bool>[];
        final end = startWith(
          ['source_released', 'waiting_for_user'],
          released: released,
        );
        await until(() => otzaria.stagesSeen.length == 2);
        expect(controller.driveNotice, DriveNotice.keep);
        expect(released, [true, false]);
        finish();
        await end;
      });

      test('מילה לא מוכרת אינה משנה את מצב הכונן', () async {
        final end = startWith(['source_released', 'from_the_future']);
        await until(() => otzaria.stagesSeen.length == 2);
        expect(controller.driveNotice, DriveNotice.disconnectNow);
        finish();
        await end;
      });

      test('הרצה חדשה אחרי שחרור מתחילה באזהרה', () async {
        otzaria.result = _final('completed');
        final first = startWith(['source_released']);
        await until(() => otzaria.stagesSeen.isNotEmpty);
        finish();
        await first;
        await build();

        otzaria
          ..reportsToSend = [_report('started')]
          ..stagesSeen = []
          ..gate = Completer<void>();
        final second = controller.updateViaOtzaria();
        await until(() => otzaria.stagesSeen.isNotEmpty);
        expect(controller.driveNotice, DriveNotice.keep);
        finish();
        await second;
      });
    });

    test('הפעלה שנכשלה — נוסח מתורגם, הפרטים ביומן, והדגל יורד', () async {
      otzaria.launchError = const ProcessException('otzaria.exe', [], 'boom');

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);

      expect(
        controller.errorMessage,
        AppL10n.strings.libraryDomain.handoffLaunchFailed,
      );
      expect(controller.errorMessage, isNot(contains('ProcessException')));
      await AppLogger.instance.flush();
      final log = File(AppLogger.instance.filePath).readAsStringSync();
      expect(log, contains('boom'));
      expect(controller.isOtzariaUpdating, isFalse);
      expect(controller.stageText, isNull);
      expect(await store().load(), isNull);
    });

    test('אין התקנה מזוהה — הנוסח המתורגם של אוצריא עצמה', () async {
      otzaria.launchError = OtzariaUserError('לא נמצאה התקנה');

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(controller.errorMessage, 'לא נמצאה התקנה');
    });

    test('המתנה שזורקת — כשל מתורגם, והחסימה יורדת', () async {
      otzaria.watchThrows = StateError('קריאה');

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(
        controller.errorMessage,
        AppL10n.strings.task.otzariaUpdateFailed,
      );
      expect(controller.isOtzariaUpdating, isFalse);
    });

    test('הכלי נסגר בזמן ההמתנה — הבקשה נשמרת לפתיחה הבאה', () async {
      otzaria
        ..gate = Completer<void>()
        ..result = const LibraryMirrorUpdateResult(
          LibraryMirrorWatchEnd.stopped,
        );
      final run = controller.updateViaOtzaria();
      await until(() => otzaria.cancelProbe != null);

      controller.dispose();
      expect(otzaria.cancelProbe!(), isTrue);
      otzaria.gate!.complete();

      expect(await run, LibraryHandoffEnd.unconfirmed);
      expect((await store().load())?.handoff.requestId, 'r1');
      await build();
    });

    test('הפסקת המתנה מגיעה לשכבה שמחכה', () async {
      otzaria.gate = Completer<void>();
      final run = controller.updateViaOtzaria();
      await until(() => otzaria.cancelProbe != null);
      expect(otzaria.cancelProbe!(), isFalse);

      controller.stopWaitingForOtzaria();
      expect(otzaria.cancelProbe!(), isTrue);

      otzaria.gate!.complete();
      await run;
    });

    test('הפסקה שנשארה מהפעם הקודמת אינה קוטעת הרצה חדשה', () async {
      controller.stopWaitingForOtzaria();

      await controller.updateViaOtzaria();

      expect(otzaria.cancelProbe!(), isFalse);
    });

    test('בלי בדיקה טרייה שלפניה — אין מה למסור', () async {
      controller.dispose();
      controller = LibraryModuleController(
        dataDir: tempDir.path,
        manager: manager,
        otzariaHandoff: otzaria,
      );

      await expectLater(
        controller.updateViaOtzaria,
        throwsA(isA<StateError>()),
      );
    });

    test('הפורט של "עדכון כאן" מעביר את הסיום כמו שהוא', () async {
      otzaria.result = _final('declined');
      expect(
        await LibraryModulePort(controller).handOffToOtzaria(),
        LibraryHandoffEnd.declined,
      );
    });
  });

  group('המסד מעודכן, וקובצי החיפוש החכם שבכונן חסרים כאן', () {
    const missing = (id: 'app files', installed: false);
    const installed = (id: 'app files', installed: true);

    Future<void> restart(SmartSearchDriveSet? driveSet) async {
      controller.dispose();
      await build(dbUpdate: false, driveSet: driveSet);
    }

    setUp(() => restart(missing));

    void expectOffered() {
      expect(controller.status, LibraryModuleStatus.updateAvailable);
      expect(controller.smartSearchOnly, isTrue);
      expect(controller.companionsOnly, isTrue);
      expect(
        controller.pendingCompanionNames,
        AppL10n.strings.libraryDomain.companionSemanticName,
      );
    }

    void expectSilent() {
      expect(controller.status, LibraryModuleStatus.upToDate);
      expect(controller.smartSearchPending, isFalse);
      expect(controller.pendingCompanionNames, isEmpty);
    }

    test('מוצע, ונמסר לאוצריא', () async {
      expectOffered();
      expect(await controller.canUpdateViaOtzaria(), isTrue);
    });

    test('כבר מותקן, או שאין מסירה — לא מוצע', () async {
      await restart(installed);
      expectSilent();

      await restart(missing);
      for (final (block, release) in [
        (() => otzaria.capable = false, () => otzaria.capable = true),
        (
          () => manager.activeDbMatches = false,
          () => manager.activeDbMatches = true
        ),
        (() => manager.indexCurrent = false, () => manager.indexCurrent = true),
      ]) {
        block();
        await controller.checkForUpdate();
        expectSilent();
        expect(await controller.canUpdateViaOtzaria(), isFalse);
        release();
        await controller.checkForUpdate();
        expectOffered();
      }
    });

    test('אוצריא התקינה: הסתיים, ואם הסט יוסר הוא יוצע שוב', () async {
      otzaria
        ..result = _final('up_to_date')
        ..onWatch = () => manager.driveSet = installed;

      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.completed);

      expectSilent();
      expect(manager.recorded, isEmpty);
      expect(await store().load(), isNull);

      await restart(missing);
      expectOffered();
    });

    for (final outcome in [
      'up_to_date',
      'completed',
      'failed',
      'blocked',
      'rejected',
      'a_later_word',
    ]) {
      test('$outcome והסט עדיין חסר: נאמר פעם אחת, ולא מוצע שוב', () async {
        otzaria.result = _final(outcome);

        expect(
          await controller.updateViaOtzaria(),
          LibraryHandoffEnd.smartSearchNotInstalled,
        );

        expect(
          controller.applyNote,
          '${AppL10n.strings.task.smartSearchNotInstalled}\nהודעה של אוצריא',
        );
        expectSilent();
        expect(manager.recorded, isEmpty);

        await restart(missing);
        expectSilent();
        expect(await controller.canUpdateViaOtzaria(), isFalse);

        // Another app, or other files on the drive.
        await restart((id: 'other', installed: false));
        expectOffered();
      });
    }

    for (final outcome in ['declined', 'cancelled', 'busy', 'superseded']) {
      test('$outcome אינו תשובה: מוצע שוב', () async {
        otzaria.result = _final(outcome);
        await controller.updateViaOtzaria();
        expectOffered();
      });
    }

    test('התשובה נקראת גם כשהכלי נסגר בינתיים', () async {
      Future<void> answeredWhileClosed(SmartSearchDriveSet now) async {
        await store().save(
          PendingLibraryHandoff(
            handoff: LibraryMirrorHandoff(
              requestId: 'old',
              handedOffAt: DateTime.now().toUtc(),
              dataRoot: tempDir.path,
            ),
            dbPath: '/db/seforim.db',
            smartSearchOffer: missing.id,
          ),
        );
        otzaria.last = _report('up_to_date', final_: true);
        await controller.reconcileOtzariaHandoff();
        expect(await store().load(), isNull);
        manager.driveSet = now;
        await controller.checkForUpdate();
        expectSilent();
      }

      await answeredWhileClosed(installed);
      expect(await store().answeredSmartSearch(), isNull);
      await answeredWhileClosed(missing);
      expect(await store().answeredSmartSearch(), missing.id);
    });

    test('עם קבצים נלווים: הכול נמסר יחד', () async {
      manager.companions = {CompanionAsset.dictionary};
      await controller.checkForUpdate();

      final t = AppL10n.strings.libraryDomain;
      expect(controller.smartSearchOnly, isFalse);
      expect(controller.companionsOnly, isTrue);
      expect(
        controller.pendingCompanionNames,
        '${t.companionDictionaryName}, ${t.companionSemanticName}',
      );
      expect(await controller.canUpdateViaOtzaria(), isTrue);
    });

    test('התלמוד ממתין: הכלי מתקין אותו קודם, ואז החיפוש החכם מוצע', () async {
      manager.companions = {CompanionAsset.talmud};
      await controller.checkForUpdate();
      expect(controller.companionsOnly, isTrue);
      expect(controller.smartSearchPending, isFalse);
      expect(await controller.canUpdateViaOtzaria(), isFalse);

      manager.companions = const {};
      await controller.checkForUpdate();
      expectOffered();
    });

    test('אי אפשר לבדוק מה הותקן — לא נאמר שהותקן', () async {
      for (final outcome in ['completed', 'up_to_date']) {
        await restart(missing);
        otzaria
          ..result = _final(outcome)
          ..onWatch = () => manager.driveSet = null;
        expect(
          await controller.updateViaOtzaria(),
          LibraryHandoffEnd.unconfirmed,
          reason: outcome,
        );
        await store().forgetAnsweredSmartSearch();
      }
    });

    test('עדכון מסד ממתין: המסירה היא שלו', () async {
      manager.dbUpdate = true;
      await controller.checkForUpdate();
      expect(controller.smartSearchPending, isFalse);

      await controller.updateViaOtzaria();
      expect(manager.recorded, hasLength(1));
      expect(await store().answeredSmartSearch(), isNull);
    });

    test('תשובה של מחשב אחר אינה משתיקה כאן, ומסירה חדשה אינה מוחקת אותה',
        () async {
      LibraryHandoffStore of(String machine) =>
          LibraryHandoffStore(tempDir.path, machineKey: () async => machine);
      Future<void> hand(String machine, String request) => of(machine).save(
            PendingLibraryHandoff(
              handoff: LibraryMirrorHandoff(
                requestId: request,
                handedOffAt: DateTime.now().toUtc(),
                dataRoot: tempDir.path,
              ),
              dbPath: '/db/seforim.db',
              smartSearchOffer: missing.id,
            ),
          );
      await hand('a', '1');
      expect((await of('a').load())?.smartSearchOffer, missing.id);
      await of('a').clear('1', answeredSmartSearch: missing.id);
      expect(await of('b').answeredSmartSearch(), isNull);

      await hand('a', '2');
      await hand('b', '3');
      await of('b').clear('3');
      expect(await of('a').answeredSmartSearch(), missing.id);
      expect(await of('b').answeredSmartSearch(), isNull);
    });

    test('בלי רישום אין שואלים איזה מחשב זה', () async {
      var asked = 0;
      final empty = LibraryHandoffStore(
        p.join(tempDir.path, 'empty'),
        machineKey: () async => '${asked++}',
      );
      expect(await empty.load(), isNull);
      expect(await empty.answeredSmartSearch(), isNull);
      expect(asked, 0);
    });

    testWidgets('דף הספרייה אומר מה חסר ומי תתקין', (tester) async {
      await pumpScreen(
        tester,
        LibraryScreen(
          library: controller,
          otzariaIsRunning: false,
          isDownloading: false,
          onProcessStateChanged: () async => true,
          onCloseOtzaria: () async => true,
          onRequestReindex: () async {},
          onGoToSettings: () {},
        ),
      );
      final t = AppL10n.strings.pages;
      expect(find.byKey(ShellKeys.librarySmartSearchPending), findsOneWidget);
      expect(
        find.text(t.libChipCompanions(controller.pendingCompanionNames)),
        findsOneWidget,
      );
      expect(find.text(t.chipUpToDate), findsNothing);
    });
  });

  // הכלי נסגר בזמן ההמתנה: הרישומים של המחשב הזה נכתבים בפתיחה הבאה.
  group('בירור בפתיחה הבאה', () {
    Future<void> leavePending() => store().save(
          PendingLibraryHandoff(
            handoff: LibraryMirrorHandoff(
              requestId: 'old',
              handedOffAt: DateTime.now().toUtc(),
              dataRoot: tempDir.path,
            ),
            dbPath: '/db/seforim.db',
            fromVersion: 1,
            latestVersion: 2,
            latestContentTag: 'v2',
          ),
        );

    test('completed שנכתב בינתיים — נרשם, והבקשה נמחקת', () async {
      await leavePending();
      otzaria.last = _report('completed', final_: true);

      await controller.reconcileOtzariaHandoff();

      expect(manager.recorded.single['latestContentTag'], 'v2');
      expect(controller.isOtzariaUpdating, isFalse);
      expect(await store().load(), isNull);
    });

    test('completed והמסד לא נקרא — הבקשה נשמרת לניסיון הבא', () async {
      await leavePending();
      otzaria.last = _report('completed', final_: true);
      manager.dbUnreadable = true;

      await controller.reconcileOtzariaHandoff();
      expect((await store().load())?.handoff.requestId, 'old');

      manager.dbUnreadable = false;
      await controller.reconcileOtzariaHandoff();
      expect(manager.recorded, hasLength(2));
      expect(await store().load(), isNull);
    });

    test('שורה סופית אחרת — נמחקת בלי רישום', () async {
      await leavePending();
      otzaria.last = _report('declined', final_: true);

      await controller.reconcileOtzariaHandoff();

      expect(manager.recorded, isEmpty);
      expect(await store().load(), isNull);
    });

    test('בלי שורה סופית ואוצריא סגורה — נמחקת, לעולם לא הצלחה', () async {
      await leavePending();
      otzaria.last = _report('started');

      await controller.reconcileOtzariaHandoff();

      expect(manager.recorded, isEmpty);
      expect(controller.isOtzariaUpdating, isFalse);
      expect(await store().load(), isNull);
    });

    test('דיאלוג האישור הראשוני בלי שורה עדיין שומר וחוסם מסירה פתוחה',
        () async {
      await leavePending();
      otzaria.running = true;

      await controller.reconcileOtzariaHandoff();

      expect(controller.isOtzariaUpdating, isTrue);
      expect((await store().load())?.handoff.requestId, 'old');
      expect(controller.stageText,
          AppL10n.strings.libraryDomain.handoffWaitingForUser);
    });

    test('גיל הבקשה אינו הוכחה שהעדכון באוצריא הסתיים', () async {
      await store().save(
        PendingLibraryHandoff(
          handoff: LibraryMirrorHandoff(
            requestId: 'old',
            handedOffAt:
                DateTime.now().toUtc().subtract(const Duration(days: 2)),
            dataRoot: tempDir.path,
          ),
          dbPath: '/db/seforim.db',
        ),
      );
      otzaria
        ..running = true
        ..last = _report('started');

      await controller.reconcileOtzariaHandoff();

      expect(controller.isOtzariaUpdating, isTrue);
      expect((await store().load())?.handoff.requestId, 'old');
    });

    test('שורה שאינה סופית ואוצריא פתוחה — חוסמים עד שהיא מסיימת', () async {
      await leavePending();
      otzaria
        ..running = true
        ..last = _report('started');

      await controller.reconcileOtzariaHandoff();

      expect(controller.isOtzariaUpdating, isTrue);
      expect(await controller.canUpdateViaOtzaria(), isFalse);

      otzaria.whileRunning!.complete(_final('completed'));
      await until(() => !controller.isOtzariaUpdating);

      expect(manager.recorded, hasLength(1));
      expect(await store().load(), isNull);
    });

    test('בדיקת פתיחה לאחר בירור אינה מוחקת staging של אוצריא', () async {
      final db = File(p.join(tempDir.path, 'seforim.db'));
      await db.writeAsString('active library');
      final staging = File('${db.path}.new');
      await staging.writeAsString('extracted library awaiting swap');
      final realManager = LibraryManager(dataDir: tempDir.path);
      await realManager.setCustomDbPath(db.path, explicit: true);
      controller.dispose();
      controller = LibraryModuleController(
        dataDir: tempDir.path,
        manager: realManager,
        otzariaHandoff: otzaria,
      );
      otzaria.controller = controller;
      await store().save(PendingLibraryHandoff(
        handoff: LibraryMirrorHandoff(
          requestId: 'old',
          handedOffAt: DateTime.now().toUtc(),
          dataRoot: tempDir.path,
        ),
        dbPath: db.path,
      ));
      otzaria
        ..running = true
        ..last = _report('started');
      await controller.reconcileOtzariaHandoff();
      await controller.checkForUpdate();
      expect(await staging.readAsString(), 'extracted library awaiting swap');
      expect(controller.isOtzariaUpdating, isTrue);
    });

    test('הרשומה של המחשב הזה בלבד, ו-clear של בקשה אחרת אינו מוחק', () async {
      final here =
          LibraryHandoffStore(tempDir.path, machineKey: () async => 'a');
      final there =
          LibraryHandoffStore(tempDir.path, machineKey: () async => 'b');
      await here.save(
        PendingLibraryHandoff(
          handoff: LibraryMirrorHandoff(
            requestId: 'mine',
            handedOffAt: DateTime.now().toUtc(),
            dataRoot: tempDir.path,
          ),
          dbPath: '/db/seforim.db',
        ),
      );

      expect(await there.load(), isNull);
      await there.clear('mine');
      await here.clear('newer');
      expect((await here.load())?.handoff.requestId, 'mine');
      await here.clear('mine');
      expect(await here.load(), isNull);
    });

    test('rejected בלי מזהה — נמחקת בלי רישום', () async {
      await leavePending();
      otzaria.last = LibraryMirrorUpdateReport(
        request: null,
        outcomeName: 'rejected',
        isFinal: true,
        at: DateTime.now().toUtc(),
      );

      await controller.reconcileOtzariaHandoff();

      expect(manager.recorded, isEmpty);
      expect(await store().load(), isNull);
    });

    test('בזמן הבירור אין מסירה חדשה — רק נוסח מתורגם, בלי חריג', () async {
      await leavePending();
      otzaria.lastGate = Completer<void>();

      final reconcile = controller.reconcileOtzariaHandoff();
      await pumpEventQueue();

      expect(controller.isOtzariaUpdating, isTrue);
      await controller.checkForUpdate();
      await controller.update();
      expect(manager.checks, 1);
      expect(manager.applies, 0);
      expect(await controller.canUpdateViaOtzaria(), isFalse);
      expect(await controller.updateViaOtzaria(), LibraryHandoffEnd.failed);
      expect(
        controller.errorMessage,
        AppL10n.strings.home.libraryApplyActive,
      );
      expect(otzaria.requests, 0);

      otzaria.lastGate!.complete();
      await reconcile;
    });

    test('אין בקשה ממתינה — דבר אינו קורה', () async {
      await controller.reconcileOtzariaHandoff();

      expect(manager.recorded, isEmpty);
      expect(controller.isOtzariaUpdating, isFalse);
    });
  });
}
