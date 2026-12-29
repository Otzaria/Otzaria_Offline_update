import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/defender_module_controller.dart';
import 'package:launcher_app/src/defender/defender_installer.dart';
import 'package:launcher_app/src/defender/defender_models.dart';
import 'package:launcher_app/src/defender/defender_scanner.dart';
import 'package:launcher_app/src/screens/defender/defender_apply_time.dart';
import 'package:launcher_app/src/screens/defender/defender_page.dart';
import 'package:launcher_app/src/screens/defender/defender_task_card.dart';
import 'package:launcher_app/src/screens/home/home_page.dart';
import 'package:launcher_app/src/screens/home/home_view_model.dart';
import 'package:launcher_app/src/screens/settings_screen.dart';
import 'package:launcher_app/src/services/byte_size.dart';
import 'package:launcher_app/src/services/timestamps.dart';
import 'package:launcher_app/src/settings/settings_controller.dart';
import 'package:launcher_app/src/shell/home_guidance.dart';
import 'package:launcher_app/src/shell/shell_keys.dart';
import 'package:launcher_app/src/shell/shell_navigator.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaArch;

import 'home_fixtures.dart';
import 'test_harness.dart';

DefenderPackage _package(
  DefenderArch arch, {
  String version = '1.465.64.0',
  String? deltaVersion,
  bool frozen = false,
}) =>
    DefenderPackage(
      arch: arch,
      version: version,
      engineVersion: '1.1.26110.6',
      file: DefenderPackage.relativeFile(arch, version),
      sizeBytes: 224885192,
      sha256: 'ab' * 32,
      downloadedAt: DateTime.utc(2026, 12, 1, 12),
      deltaFrozen: frozen,
      delta: deltaVersion == null
          ? null
          : DefenderDelta(
              version: deltaVersion,
              file: DefenderDelta.relativeFile(arch, deltaVersion),
              sizeBytes: 3090856,
              sha256: 'cd' * 32,
              downloadedAt: DateTime.utc(2026, 12, 12, 12),
            ),
    );

DefenderMachineState _machine(String version) => DefenderMachineState(
      signatureVersion: version,
      baseVersion: defenderBaseOf(version),
      engineVersion: '1.1.26110.6',
    );

DefenderStepResult _result(
  DefenderStepKind kind, {
  required bool applied,
}) =>
    DefenderStepResult(
      DefenderPlanStep(
        kind: kind,
        version: kind == DefenderStepKind.full ? '1.465.64.0' : '1.465.67.0',
        sizeBytes: 5,
        sha256: 'ab',
        sourcePath: 'x',
      ),
      applied: applied,
    );

/// בלי דיסק ובלי תהליכים: האריזה והסריקה נעצרות עד ש-[releaseApply] או
/// [releaseScan] משחררים אותן.
class _FakeDefender extends DefenderModuleController {
  _FakeDefender(
    String dir, {
    this.package,
    this.otherArch,
    bool windows = true,
  }) : super(
          mirrorRootDir: dir,
          isWindows: windows,
          machineArch: () => OtzariaArch.x64,
        );

  DefenderPackage? package;
  DefenderPackage? otherArch;
  int loads = 0;
  int applies = 0;
  int scans = 0;
  String? scannedTarget;
  int cancels = 0;
  Object? removeError;
  DefenderMachineState? machineAfter;
  int serviceStarts = 0;
  Duration elapsed = Duration.zero;

  @override
  Duration applyElapsed() => elapsed;

  Completer<DefenderServiceOutcome>? _service;

  Completer<DefenderApplyOutcome>? _apply;
  Completer<DefenderScanOutcome>? _scan;

  @override
  DefenderPackage? get packageForThisMachine => package;

  @override
  bool get hasAnyPackage => package != null || otherArch != null;

  @override
  Future<void> load() async {
    loads++;
    notifyListeners();
  }

  @override
  Future<DefenderApplyOutcome> applyFromDrive() async {
    applies++;
    lastApply = null;
    isApplying = true;
    notifyListeners();
    final outcome = await (_apply = Completer()).future;
    machineState = machineAfter ?? machineState;
    lastApply = outcome;
    isApplying = false;
    notifyListeners();
    return outcome;
  }

  void releaseApply(DefenderApplyOutcome outcome) => _apply!.complete(outcome);

  @override
  Future<DefenderServiceOutcome> startService() async {
    serviceStarts++;
    isStartingService = true;
    notifyListeners();
    final outcome = await (_service = Completer()).future;
    if (outcome is DefenderServiceStarted) {
      machineState = machineState?.withService(true);
    }
    isStartingService = false;
    notifyListeners();
    return outcome;
  }

  void releaseService(DefenderServiceOutcome outcome) =>
      _service!.complete(outcome);

  @override
  Future<DefenderScanOutcome> scan(String target) async {
    scans++;
    scannedTarget = target;
    isScanning = true;
    notifyListeners();
    final outcome = await (_scan = Completer()).future;
    isScanning = false;
    notifyListeners();
    return outcome;
  }

  void releaseScan(DefenderScanOutcome outcome) => _scan!.complete(outcome);

  @override
  void cancelScan() {
    cancels++;
    _scan?.complete(const DefenderScanCancelled());
  }

  void startRemoving() {
    isRemoving = true;
    notifyListeners();
  }

  @override
  Future<void> removeFromDrive() async {
    if (removeError != null) throw removeError!;
    package = null;
    otherArch = null;
    notifyListeners();
  }
}

void main() {
  late Directory tempDir;
  late _FakeDefender defender;
  final t = stringsOf().defender;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('defender_page_test');
  });

  tearDown(() {
    defender.dispose();
    tempDir.deleteSync(recursive: true);
  });

  Widget page({
    bool readOnly = false,
    bool mirrorLocked = false,
    bool downloadPending = false,
    bool windows = true,
  }) =>
      DefenderPage(
        controller: defender,
        scanPath: r'D:\Otzaria\Updater',
        readOnly: readOnly,
        mirrorLocked: mirrorLocked,
        downloadPending: downloadPending,
        isWindows: windows,
      );

  _FakeDefender fake({
    DefenderPackage? package,
    DefenderPackage? otherArch,
    bool windows = true,
  }) =>
      defender = _FakeDefender(
        tempDir.path,
        package: package,
        otherArch: otherArch,
        windows: windows,
      );

  Finder key(String value) => find.byKey(ValueKey(value));

  VoidCallback? pressed(WidgetTester tester, String value) =>
      tester.widget<ActionButton>(key(value)).onPressed;

  group('מצבי הדף', () {
    testWidgets('אין חבילה: מצב ריק שמסביר איך מביאים אחת, וטעינה בפתיחה', (
      tester,
    ) async {
      fake();
      await pumpScreen(tester, page());
      await tester.pump();

      expect(defender.loads, 1);
      expect(find.text(t.emptyTitle), findsOneWidget);
      expect(find.text(t.emptyBody), findsOneWidget);
      expect(key('defender.apply'), findsNothing);
      expect(key('defender.remove'), findsNothing);
      // הסריקה אינה תלויה בחבילה.
      expect(pressed(tester, 'defender.scan'), isNotNull);
    });

    testWidgets('חבילה רק לארכיטקטורה אחרת: אומר איזו חסרה, ומאפשר מחיקה', (
      tester,
    ) async {
      fake(otherArch: _package(DefenderArch.arm64));
      await pumpScreen(tester, page());

      expect(find.text(t.emptyArchTitle('x64')), findsOneWidget);
      expect(find.text(t.emptyArchBody), findsOneWidget);
      expect(key('defender.apply'), findsNothing);
      expect(pressed(tester, 'defender.remove'), isNotNull);
    });

    testWidgets('בכונן גרסה חדשה: פרטי הכונן, גרסה לא ידועה, והכפתור פעיל', (
      tester,
    ) async {
      final package = _package(DefenderArch.x64);
      fake(package: package);
      await pumpScreen(tester, page());

      expect(find.text(t.driveVersion(package.version)), findsOneWidget);
      expect(
        find.text(
          t.driveDetails(
            formatStoreLocalDate(package.downloadedAt),
            formatBytes(package.sizeBytes),
          ),
        ),
        findsOneWidget,
      );
      expect(find.text(t.installedUnknown), findsOneWidget);
      expect(find.text(t.applyBody), findsOneWidget);
      expect(pressed(tester, 'defender.apply'), isNotNull);
    });

    testWidgets('מותקנת גרסה חדשה יותר: הכפתור מושבת והדף אומר שעדכני', (
      tester,
    ) async {
      fake(package: _package(DefenderArch.x64)).machineState = _machine(
        '1.465.70.0',
      );
      await pumpScreen(tester, page());

      expect(pressed(tester, 'defender.apply'), isNull);
      expect(find.text(t.applyNotNeeded), findsOneWidget);
      expect(find.text(t.upToDate), findsOneWidget);
      expect(find.text(t.installedVersionTitle('1.465.70.0')), findsOneWidget);
    });

    testWidgets('תאריך העדכון האחרון במחשב מוצג מתחת לגרסה', (tester) async {
      final applied = DateTime.now().subtract(const Duration(days: 10));
      fake(package: _package(DefenderArch.x64)).machineState =
          DefenderMachineState(
        signatureVersion: '1.400.0.0',
        appliedAt: applied,
      );
      await pumpScreen(tester, page());

      expect(
        find.text(
          t.installedApplied(
            formatStoreLocalDate(applied),
            defender.daysSinceApplied()!,
          ),
        ),
        findsOneWidget,
      );
    });

    Future<List<String>> snacks(Future<void> Function() body) async {
      final messages = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message?.startsWith('UiSnack') ?? false) messages.add(message!);
      };
      // testWidgets בודק את debugPrint לפני ה-tearDown, ולכן מחזירים כאן.
      try {
        await body();
      } finally {
        debugPrint = previousPrint;
      }
      return messages;
    }

    testWidgets('Defender כבוי: אזהרה, העדכון מושבת, וההפעלה מאפשרת אותו', (
      tester,
    ) async {
      fake(package: _package(DefenderArch.x64)).machineState =
          _machine('1.400.0.0').withService(false);
      final messages = await snacks(() async {
        await pumpScreen(tester, page());

        expect(key('defender.service.stopped'), findsOneWidget);
        expect(find.text(t.serviceStoppedChip), findsOneWidget);
        expect(pressed(tester, 'defender.apply'), isNull);

        await tester.tap(key('defender.service.start'));
        await tester.pump();
        expect(defender.serviceStarts, 1);
        expect(find.text(t.serviceStarting), findsOneWidget);
        expect(pressed(tester, 'defender.service.start'), isNull);

        defender.releaseService(const DefenderServiceStarted());
        await tester.pump();
        await tester.pump();
      });

      expect(messages.single, contains(t.serviceStarted));
      expect(key('defender.service.stopped'), findsNothing);
      expect(pressed(tester, 'defender.apply'), isNotNull);
    });

    testWidgets('הפעלה שנכשלה: הודעה עם הקוד, והאזהרה נשארת', (tester) async {
      fake(package: _package(DefenderArch.x64)).machineState =
          _machine('1.400.0.0').withService(false);
      final messages = await snacks(() async {
        await pumpScreen(tester, page());
        await tester.tap(key('defender.service.start'));
        await tester.pump();
        defender.releaseService(const DefenderServiceFailed(1058));
        await tester.pump();
        await tester.pump();
      });

      expect(messages.single, contains(t.serviceStartFailed(1058)));
      expect(key('defender.service.stopped'), findsOneWidget);
    });

    testWidgets('לא ווינדוס: הסבר בלבד, בלי כפתורי עדכון וסריקה', (
      tester,
    ) async {
      fake(windows: false, otherArch: _package(DefenderArch.x64));
      await pumpScreen(tester, page(windows: false));

      expect(find.text(t.windowsOnlyTitle), findsOneWidget);
      expect(key('defender.apply'), findsNothing);
      expect(key('defender.scan'), findsNothing);
    });
  });

  group('תוכנית משני שלבים', () {
    Future<void> open(WidgetTester tester, {bool frozen = false}) async {
      fake(
        package: _package(
          DefenderArch.x64,
          deltaVersion: '1.465.67.0',
          frozen: frozen,
        ),
      );
      await pumpScreen(tester, page());
    }

    testWidgets('לפני הלחיצה: שני השלבים, הסבר, וחלון הרשאה אחד', (
      tester,
    ) async {
      await open(tester);

      expect(find.text(t.planTwoSteps), findsOneWidget);
      expect(find.text(t.planWhyTwo), findsOneWidget);
      expect(find.text(t.stepFullTitle), findsOneWidget);
      expect(find.text(t.stepDeltaTitle), findsOneWidget);
      expect(
        find.text(t.stepFullDetail(formatBytes(224885192))),
        findsOneWidget,
      );
      expect(find.text(t.stepDeltaDetail('1.465.67.0')), findsOneWidget);
      expect(find.byType(StageRow), findsNWidgets(2));
      expect(find.text(t.applyBody), findsOneWidget);
      expect(key('defender.delta'), findsOneWidget);
      expect(key('defender.frozen'), findsNothing);
      expect(pressed(tester, 'defender.apply'), isNotNull);
    });

    testWidgets('גיבוי אפשרי: הדף מזהיר מראש על בקשת הרשאה נוספת', (
      tester,
    ) async {
      fake(package: _package(DefenderArch.x64, deltaVersion: '1.465.67.0'))
          .machineState = _machine('1.465.10.0');
      await pumpScreen(tester, page());
      expect(key('defender.apply.fallback'), findsOneWidget);
      expect(find.text(t.planFallbackNote), findsOneWidget);

      defender.machineState = _machine('1.465.65.0');
      defender.notifyListeners();
      await tester.pump();
      expect(key('defender.apply.fallback'), findsNothing);
    });

    testWidgets('עדכון יומי בלבד: שלב אחד, בלי הסבר על שניים', (tester) async {
      await open(tester);
      defender.machineState = _machine('1.465.10.0');
      defender.notifyListeners();
      await tester.pump();

      expect(find.text(t.planOneStep), findsOneWidget);
      expect(find.text(t.planWhyTwo), findsNothing);
      expect(find.text(t.stepFullTitle), findsNothing);
      expect(find.text(t.stepDeltaTitle), findsOneWidget);
      expect(find.byType(StageRow), findsOneWidget);
    });

    testWidgets('זמן: צפוי לפני ההרצה, ובמהלכה צפוי ושחלף שמתעדכן', (
      tester,
    ) async {
      await open(tester);
      expect(find.text(t.applyExpected(full: true)), findsOneWidget);
      expect(key('defender.apply.time'), findsNothing);

      await tester.tap(key('defender.apply'));
      await tester.pump();
      expect(
        find.text(
          '${t.applyElapsed('00:00')} · ${t.applyExpected(full: true)}',
        ),
        findsOneWidget,
      );

      defender.elapsed = const Duration(seconds: 75);
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining(t.applyElapsed('01:15')), findsOneWidget);

      defender.elapsed = const Duration(minutes: 6);
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.text('${t.applyElapsed('06:00')} · ${t.applySlow}'),
        findsOneWidget,
      );

      defender.releaseApply(const DefenderDeclined());
      await tester.pump();
      expect(key('defender.apply.time'), findsNothing);
    });

    testWidgets('עדכון יומי: הזמן הצפוי קצר', (tester) async {
      await open(tester);
      defender.machineState = _machine('1.465.10.0');
      defender.notifyListeners();
      await tester.pump();
      expect(find.text(t.applyExpected(full: false)), findsOneWidget);
    });

    testWidgets('אחרי ההרצה: כל שלב מסומן כהושלם', (tester) async {
      await open(tester);
      await tester.tap(key('defender.apply'));
      await tester.pump();
      expect(find.byType(StageRow), findsNWidgets(2));
      expect(find.text(t.planTwoSteps), findsNothing);

      defender
        ..machineAfter = _machine('1.465.67.0')
        ..releaseApply(
          DefenderUpdated('1.465.67.0', [
            _result(DefenderStepKind.full, applied: true),
            _result(DefenderStepKind.delta, applied: true),
          ]),
        );
      await tester.pump();

      expect(find.byType(StageRow), findsNWidgets(2));
      expect(find.text(t.stepApplied), findsNWidgets(2));
      expect(find.text(t.applyUpdated('1.465.67.0')), findsOneWidget);
    });

    testWidgets('בדיקה שלא הוכרעה: בלי להאשים בשינוי הקובץ', (tester) async {
      await open(tester);
      await tester.tap(key('defender.apply'));
      await tester.pump();
      defender.releaseApply(
        const DefenderSignatureInvalid('0x800B0109', inconclusive: true),
      );
      await tester.pump();

      expect(key('defender.apply.inconclusive'), findsOneWidget);
      expect(key('defender.apply.tamper'), findsNothing);
    });

    testWidgets('חזרה לחלון אחרי עדכון ידני: המצב נקרא מחדש והכשל נעלם', (
      tester,
    ) async {
      await open(tester);
      await tester.tap(key('defender.apply'));
      await tester.pump();
      defender.releaseApply(const DefenderApplyFailed('x'));
      await tester.pump();
      expect(key('defender.apply.failed'), findsOneWidget);

      Future<void> resume() async {
        tester.binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump();
      }

      final loads = defender.loads;
      defender.isApplying = true;
      await resume();
      expect(defender.loads, loads, reason: 'לא קוראים באמצע עדכון');

      defender.isApplying = false;
      await resume();
      expect(defender.loads, loads + 1);
      expect(key('defender.apply.failed'), findsOneWidget);

      defender.machineState = _machine('1.465.67.0');
      await resume();
      expect(key('defender.apply.failed'), findsNothing);
    });

    testWidgets('שעון שמפגר: הודעה, והעדכון נשאר פעיל', (tester) async {
      final signed = DateTime.now().add(const Duration(days: 400));
      fake(
        package: DefenderPackage(
          arch: DefenderArch.x64,
          version: '1.465.64.0',
          file: 'x',
          sizeBytes: 1,
          sha256: 'ab',
          downloadedAt: signed,
          signedAt: signed,
        ),
      );
      await pumpScreen(tester, page());
      expect(key('defender.clock'), findsOneWidget);
      expect(pressed(tester, 'defender.apply'), isNotNull);
    });

    testWidgets('כשל חלקי: שלב שהושלם ושלב שלא', (tester) async {
      await open(tester);
      await tester.tap(key('defender.apply'));
      await tester.pump();
      defender.releaseApply(
        DefenderApplyFailed('x', exitCode: 1, results: [
          _result(DefenderStepKind.full, applied: true),
          _result(DefenderStepKind.delta, applied: false),
        ]),
      );
      await tester.pump();

      expect(find.text(t.stepApplied), findsOneWidget);
      expect(find.text(t.stepNotApplied), findsOneWidget);
      expect(find.text(t.applyFailedTitle), findsOneWidget);
    });

    testWidgets('עדכונים יומיים מושהים: הדף אומר זאת', (tester) async {
      await open(tester, frozen: true);
      expect(find.text(t.deltaFrozenNote), findsOneWidget);
    });
  });

  group('עדכון', () {
    Future<void> startApply(WidgetTester tester) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page());
      await tester.tap(key('defender.apply'));
      await tester.pump();
    }

    testWidgets('בזמן העדכון: שורת התקדמות, והכפתורים נעולים', (tester) async {
      await startApply(tester);

      expect(defender.applies, 1);
      expect(find.text(t.applyRunning), findsOneWidget);
      expect(find.text(t.stepFullTitle), findsOneWidget);
      expect(find.byType(StageRow), findsOneWidget);
      expect(find.byType(AppProgressBar), findsOneWidget);
      expect(key('defender.apply'), findsNothing);
      expect(pressed(tester, 'defender.scan'), isNull);

      defender.releaseApply(const DefenderDeclined());
      await tester.pump();
    });

    testWidgets('הצלחה: הודעה עם הגרסה, והצעה לסרוק', (tester) async {
      await startApply(tester);
      defender
        ..machineAfter = _machine('1.465.64.0')
        ..releaseApply(
          DefenderUpdated('1.465.64.0', [
            _result(DefenderStepKind.full, applied: true),
          ]),
        );
      await tester.pump();

      expect(find.text(t.applyUpdated('1.465.64.0')), findsOneWidget);
      expect(find.byType(StageRow), findsOneWidget);
      expect(find.text(t.applyThenScan), findsOneWidget);
      expect(pressed(tester, 'defender.apply'), isNull);

      await tester.tap(key('defender.apply.scanAfter'));
      await tester.pump();
      expect(defender.scans, 1);
      defender.releaseScan(const DefenderScanClean());
      await tester.pump();
    });

    testWidgets('כבר עדכני והסרה מהמשתמש: הודעות שקטות', (tester) async {
      await startApply(tester);
      defender.releaseApply(const DefenderAlreadyCurrent('1.465.64.0'));
      await tester.pump();
      expect(
        find.text(t.applyAlreadyCurrent('1.465.64.0')),
        findsOneWidget,
      );

      await tester.tap(key('defender.apply'));
      await tester.pump();
      defender.releaseApply(const DefenderDeclined());
      await tester.pump();
      expect(find.text(t.applyDeclined), findsOneWidget);
      expect(find.text(t.tamperTitle), findsNothing);
    });

    for (final (name, outcome) in <(String, DefenderApplyOutcome)>[
      ('פגום', const DefenderDamaged('סכום בדיקה שגוי')),
      ('חתימה לא תקינה', const DefenderSignatureInvalid('חתימה לא תקינה')),
    ]) {
      testWidgets('$name: אזהרה בולטת שהקובץ לא הורץ', (tester) async {
        await startApply(tester);
        defender.releaseApply(outcome);
        await tester.pump();

        expect(find.text(t.tamperTitle), findsOneWidget);
        expect(find.text(t.tamperBody), findsOneWidget);
        final message = switch (outcome) {
          DefenderDamaged(:final message) ||
          DefenderSignatureInvalid(:final message) =>
            message,
          _ => '',
        };
        expect(find.text(message), findsOneWidget);
        expect(
          tester.widget<NoticeBanner>(key('defender.apply.tamper')).kind,
          NoticeKind.warning,
        );
      });
    }

    testWidgets('כשל כללי: כותרת והמלל של הכשל', (tester) async {
      await startApply(tester);
      defender.releaseApply(const DefenderApplyFailed('משהו השתבש'));
      await tester.pump();

      expect(find.text(t.applyFailedTitle), findsOneWidget);
      expect(find.text('משהו השתבש'), findsOneWidget);
    });
  });

  group('סריקה', () {
    Future<void> startScan(WidgetTester tester) async {
      fake();
      await pumpScreen(tester, page());
      expect(find.text(r'D:\'), findsOneWidget);
      await tester.tap(key('defender.scan'));
      await tester.pump();
    }

    testWidgets('בזמן הסריקה: התקדמות ו"ביטול", ושורש הכונן נסרק', (
      tester,
    ) async {
      await startScan(tester);

      expect(defender.scannedTarget, r'D:\');
      expect(find.text(t.scanRunning), findsOneWidget);
      expect(find.byType(AppProgressBar), findsOneWidget);
      expect(pressed(tester, 'defender.scan.cancel'), isNotNull);

      defender.releaseScan(const DefenderScanClean());
      await tester.pump();
    });

    testWidgets('נקי: הודעת הצלחה', (tester) async {
      await startScan(tester);
      defender.releaseScan(const DefenderScanClean());
      await tester.pump();

      expect(find.text(t.scanClean), findsOneWidget);
      expect(pressed(tester, 'defender.scan'), isNotNull);
    });

    testWidgets('איומים: אזהרה עם הפירוט, ניתן לסימון וב-LTR', (tester) async {
      await startScan(tester);
      defender.releaseScan(
        const DefenderScanThreats('Threat found: Trojan:Win32/Test'),
      );
      await tester.pump();

      expect(find.text(t.scanThreatsTitle), findsOneWidget);
      final details = tester.widget<SelectableText>(
        find.byType(SelectableText),
      );
      expect(details.data, 'Threat found: Trojan:Win32/Test');
      expect(details.textDirection, TextDirection.ltr);
      expect(
        tester.widget<NoticeBanner>(key('defender.scan.threats')).kind,
        NoticeKind.warning,
      );
    });

    testWidgets('לא זמין וכשל: כל אחד בהודעה משלו', (tester) async {
      await startScan(tester);
      defender.releaseScan(const DefenderScanUnavailable());
      await tester.pump();
      expect(find.text(t.scanUnavailable), findsOneWidget);

      await tester.tap(key('defender.scan'));
      await tester.pump();
      defender.releaseScan(const DefenderScanFailed('לא התחיל'));
      await tester.pump();
      expect(find.text(t.scanFailedTitle), findsOneWidget);
      expect(find.text('לא התחיל'), findsOneWidget);
      expect(find.text(t.scanUnavailable), findsNothing);
    });

    testWidgets('ביטול: חוזר לכפתור, בלי הודעת תוצאה', (tester) async {
      await startScan(tester);
      await tester.tap(key('defender.scan.cancel'));
      await tester.pump();

      expect(defender.cancels, 1);
      expect(pressed(tester, 'defender.scan'), isNotNull);
      expect(find.text(t.scanClean), findsNothing);
      expect(find.text(t.scanThreatsTitle), findsNothing);
      expect(find.text(t.scanFailedTitle), findsNothing);
    });
  });

  group('מחיקה מהכונן', () {
    testWidgets('אישור מוחק; ביטול לא נוגע', (tester) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page());

      await tester.tap(key('defender.remove'));
      await tester.pumpAndSettle();
      expect(find.text(t.removeConfirmTitle), findsOneWidget);
      await tester.tap(find.text(stringsOf().common.cancel));
      await tester.pumpAndSettle();
      expect(defender.package, isNotNull);

      await tester.tap(key('defender.remove'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(t.removeConfirmButton));
      await tester.pumpAndSettle();
      expect(defender.package, isNull);
      expect(find.text(t.emptyTitle), findsOneWidget);
      expect(key('defender.remove'), findsNothing);
    });

    testWidgets('כונן מוגן או נעול: הכפתור מושבת עם הסבר', (tester) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page(readOnly: true));
      expect(pressed(tester, 'defender.remove'), isNull);
      expect(find.text(t.removeReadOnly), findsOneWidget);
      // העדכון והסריקה אינם כותבים לכונן.
      expect(pressed(tester, 'defender.apply'), isNotNull);
      expect(pressed(tester, 'defender.scan'), isNotNull);
    });

    testWidgets('הורדה לכונן ממתינה או כותבת: העדכון והמחיקה מושבתים', (
      tester,
    ) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page(downloadPending: true));
      expect(pressed(tester, 'defender.remove'), isNull);
      expect(pressed(tester, 'defender.apply'), isNull);
      expect(pressed(tester, 'defender.scan'), isNotNull);
    });

    testWidgets('בזמן מחיקה הכפתור מושבת', (tester) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page());
      expect(pressed(tester, 'defender.remove'), isNotNull);

      defender.startRemoving();
      await tester.pump();
      expect(pressed(tester, 'defender.remove'), isNull);
    });

    testWidgets('מחיקה שנדחתה בגלל הורדה — הודעה ייעודית', (tester) async {
      fake(package: _package(DefenderArch.x64));
      defender.removeError = const DefenderDriveBusy();
      final messages = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message?.startsWith('UiSnack') ?? false) messages.add(message!);
      };
      // testWidgets בודק את debugPrint לפני ה-tearDown, ולכן מחזירים כאן.
      try {
        await pumpScreen(tester, page());

        await tester.tap(key('defender.remove'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(t.removeConfirmButton));
        await tester.pump();
        await tester.pump();
      } finally {
        debugPrint = previousPrint;
      }

      expect(messages.single, contains(t.removeBlockedBusy));
      expect(defender.package, isNotNull);
    });

    testWidgets('כונן נעול בהרשאות מושבת גם הוא', (tester) async {
      fake(package: _package(DefenderArch.x64));
      await pumpScreen(tester, page(mirrorLocked: true));
      expect(pressed(tester, 'defender.remove'), isNull);
    });
  });

  group('שורת הבית', () {
    testWidgets('מופיעה רק עם גרסה, ופותחת את דף Defender', (tester) async {
      fake();
      final opened = <ShellSection>[];
      await pumpScreen(tester, HomePage(model: homeScenario('uptodate')));
      expect(find.byKey(ShellKeys.defenderButton), findsNothing);

      await pumpScreen(
        tester,
        HomePage(
          model: homeScenario('uptodate'),
          defenderUpdateVersion: '1.465.64.0',
          actions: HomeActions(onOpenSection: opened.add),
        ),
      );
      await tester.pump();
      expect(find.byTooltip(t.homeTooltip('1.465.64.0')), findsOneWidget);
      expect(find.text(t.homeButton), findsOneWidget);
      await tester.tap(find.byKey(ShellKeys.defenderButton));
      expect(opened, [ShellSection.defender]);
    });

    testWidgets('בזמן משימה אחרת הכפתור פעיל, ובזמן העדכון הוא אומר זאת', (
      tester,
    ) async {
      fake();
      for (final scenario in ['task', 'uptodate']) {
        final opened = <ShellSection>[];
        await pumpScreen(
          tester,
          HomePage(
            model: scenario == 'task'
                ? HomeViewModel(
                    guidance: deriveHomeGuidance(
                      const GuidanceFacts(longTaskRunning: true),
                    ),
                  )
                : homeScenario('uptodate'),
            defenderUpdateVersion: '1.465.64.0',
            defenderApplying: scenario == 'uptodate',
            actions: HomeActions(onOpenSection: opened.add),
          ),
        );
        await tester.pump();
        expect(
          find.text(scenario == 'task' ? t.homeButton : t.homeApplying),
          findsOneWidget,
        );
        await tester.tap(find.byKey(ShellKeys.defenderButton));
        expect(opened, [ShellSection.defender]);
      }
    });
  });

  group('לצד "עדכון כאן"', () {
    Widget card({bool downloadPending = false}) => DefenderTaskCard(
          controller: defender,
          downloadPending: downloadPending,
        );

    void ready() => fake(package: _package(DefenderArch.x64)).machineState =
        _machine('1.400.0.0');

    testWidgets('מוצע, רץ עם זמן, ומסתיים', (tester) async {
      ready();
      await pumpScreen(tester, card());
      expect(find.text(t.taskOffer), findsOneWidget);

      await tester.tap(key('defender.task.apply'));
      await tester.pump();
      expect(defender.applies, 1);
      expect(key('defender.task.running'), findsOneWidget);
      expect(find.byType(DefenderApplyTime), findsOneWidget);
      expect(key('defender.task.apply'), findsNothing);

      defender
        ..machineAfter = _machine('1.465.64.0')
        ..releaseApply(const DefenderUpdated('1.465.64.0', []));
      await tester.pump();
      expect(find.text(t.applyUpdated('1.465.64.0')), findsOneWidget);
    });

    testWidgets('נדחה או נכשל: נאמר, ואפשר לנסות שוב', (tester) async {
      ready();
      await pumpScreen(tester, card());
      for (final (outcome, text) in [
        (const DefenderDeclined(), t.applyDeclined),
        (const DefenderApplyFailed('x'), t.taskFailed),
      ]) {
        await tester.tap(key('defender.task.apply'));
        await tester.pump();
        defender.releaseApply(outcome);
        await tester.pump();
        expect(find.text(text), findsOneWidget);
      }
      expect(key('defender.task.apply'), findsOneWidget);
    });

    testWidgets('כשל כשהשירות נעצר: נאמר בלי כפתור; הצלחה ישנה לא מסתירה', (
      tester,
    ) async {
      ready();
      defender
        ..machineState = _machine('1.400.0.0').withService(false)
        ..lastApply = const DefenderApplyFailed('x');
      await pumpScreen(tester, card());
      expect(find.text(t.taskFailed), findsOneWidget);
      expect(key('defender.task.apply'), findsNothing);

      defender
        ..machineState = _machine('1.400.0.0')
        ..lastApply = const DefenderUpdated('1.400.0.0', []);
      defender.notifyListeners();
      await tester.pump();
      expect(find.text(t.taskOffer), findsOneWidget);
    });

    testWidgets('לא מוצע כשאין מה לעדכן, כשהשירות עצור או בזמן הורדה', (
      tester,
    ) async {
      ready();
      await pumpScreen(tester, card(downloadPending: true));
      expect(find.byType(RowsCard), findsNothing);

      await pumpScreen(tester, card());
      expect(find.byType(RowsCard), findsOneWidget);
      for (final state in [
        _machine('1.465.64.0'),
        _machine('1.400.0.0').withService(false),
      ]) {
        defender.machineState = state;
        defender.notifyListeners();
        await tester.pump();
        expect(find.byType(RowsCard), findsNothing);
      }
    });
  });

  group('שורות ההגדרות', () {
    late SettingsController settings;

    setUp(() => settings = SettingsController(dataDir: tempDir.path));

    Widget screen({
      bool readOnly = false,
      bool mirrorLocked = false,
      VoidCallback? onOpen,
      DateTime? downloadedAt,
    }) =>
        SettingsScreen(
          controller: settings,
          onOpenLog: () {},
          launcherVersion: '1.0.0',
          readOnly: readOnly,
          mirrorLocked: mirrorLocked,
          onOpenDefender: onOpen,
          defenderPackageDownloadedAt: downloadedAt,
        );

    final s = stringsOf().settings;

    testWidgets('כבוי: רק המתג; הפעלה חושפת תקופה ו-ARM64 ושומרת', (
      tester,
    ) async {
      fake();
      await pumpScreen(tester, screen());

      expect(find.byKey(ShellKeys.settingsDefender), findsOneWidget);
      expect(find.byKey(ShellKeys.settingsDefenderPeriod), findsNothing);
      expect(find.byKey(ShellKeys.settingsDefenderArm64), findsNothing);
      expect(
        find.text(s.defenderSubtitle(formatBytes(230 * 1000 * 1000))),
        findsOneWidget,
      );

      await tester.tap(find.byKey(ShellKeys.settingsDefender));
      await tester.pumpAndSettle();
      expect(settings.settings.defenderUpdates, isTrue);
      expect(find.byKey(ShellKeys.settingsDefenderPeriod), findsOneWidget);
      expect(find.byKey(ShellKeys.settingsDefenderArm64), findsOneWidget);
      expect(find.text(s.defenderPeriodSubtitle), findsOneWidget);
      expect(find.text(s.defenderCadenceNote), findsOneWidget);
      expect(find.byKey(const ValueKey('settings.defender.downloadedOn')),
          findsNothing);

      await tester.tap(find.text(s.defenderEveryMonth));
      await tester.pumpAndSettle();
      expect(settings.settings.defenderRefreshDays, 30);
      await tester.tap(find.text(s.defenderEveryDay));
      await tester.pumpAndSettle();
      expect(settings.settings.defenderRefreshDays, 1);

      await tester.tap(find.byKey(ShellKeys.settingsDefenderArm64));
      await tester.pumpAndSettle();
      expect(settings.settings.defenderArm64, isTrue);

      await tester.tap(find.byKey(ShellKeys.settingsDefender));
      await tester.pumpAndSettle();
      expect(settings.settings.defenderUpdates, isFalse);
      expect(find.byKey(ShellKeys.settingsDefenderPeriod), findsNothing);
    });

    for (final (name, readOnly, locked) in [
      ('כונן מוגן', true, false),
      ('כונן נעול', false, true),
    ]) {
      testWidgets('$name: המתגים מושבתים ולא משתנים', (tester) async {
        fake();
        unawaited(
            settings.update(settings.settings.copyWith(defenderUpdates: true)));
        await pumpScreen(
          tester,
          screen(readOnly: readOnly, mirrorLocked: locked),
        );

        for (final k in [
          ShellKeys.settingsDefender,
          ShellKeys.settingsDefenderArm64,
        ]) {
          expect(tester.widget<AppSwitchRow>(find.byKey(k)).onChanged, isNull);
          await tester.tap(find.byKey(k));
          await tester.pumpAndSettle();
        }
        expect(settings.settings.defenderUpdates, isTrue);
        expect(settings.settings.defenderArm64, isFalse);
        expect(
          tester
              .widget<AppSegmentedControl<int>>(
                find.byType(AppSegmentedControl<int>),
              )
              .onChanged,
          isNull,
        );
      });
    }

    testWidgets('יש חבילה בכונן: מוצג מתי ירדה החבילה המלאה', (tester) async {
      fake();
      unawaited(
          settings.update(settings.settings.copyWith(defenderUpdates: true)));
      final at = DateTime(2026, 12, 1, 12);
      await pumpScreen(tester, screen(downloadedAt: at));
      expect(
        find.text(s.defenderFullDownloadedOn(formatStoreLocalDate(at))),
        findsOneWidget,
      );
    });

    testWidgets('השורה שפותחת את הדף מופיעה רק כשיש מי שפותח', (tester) async {
      fake();
      var opened = 0;
      await pumpScreen(tester, screen());
      expect(find.byKey(ShellKeys.settingsDefenderPage), findsNothing);

      await pumpScreen(tester, screen(onOpen: () => opened++));
      await tester.pump();
      await tester.tap(find.byKey(ShellKeys.settingsDefenderPage));
      expect(opened, 1);
    });
  });
}
