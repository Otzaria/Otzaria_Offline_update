import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:launcher_app/src/controllers/defender_module_controller.dart';
import 'package:launcher_app/src/defender/defender_installer.dart';
import 'package:launcher_app/src/defender/defender_mirror.dart';
import 'package:launcher_app/src/defender/defender_models.dart';
import 'package:launcher_app/src/defender/defender_scanner.dart';
import 'package:launcher_app/src/defender/defender_signature.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/settings/app_settings.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaArch;
import 'package:path/path.dart' as p;

import 'test_support.dart';

class _FakeInstaller extends DefenderInstaller {
  DefenderMachineState? machine;
  DefenderApplyOutcome outcome = const DefenderDeclined();
  DefenderApplyPlan? appliedPlan;
  void Function(DefenderApplyPlan plan)? onFallback;
  DefenderMachineState? machineAfter;
  Completer<void>? applyGate;
  DefenderServiceOutcome serviceOutcome = const DefenderServiceStarted();
  int serviceStarts = 0;

  @override
  Future<DefenderMachineState?> machineState() async => machine;

  @override
  Future<DefenderServiceOutcome> startService() async {
    serviceStarts++;
    if (serviceOutcome is DefenderServiceStarted) {
      machine = machine?.withService(true);
    }
    return serviceOutcome;
  }

  @override
  Future<DefenderApplyOutcome> apply(
    DefenderApplyPlan plan, {
    void Function(DefenderApplyPlan plan)? onFallback,
  }) async {
    appliedPlan = plan;
    this.onFallback = onFallback;
    await applyGate?.future;
    machine = machineAfter ?? machine;
    return outcome;
  }
}

DefenderMachineState _state(String version, {String? engine}) =>
    DefenderMachineState(
      signatureVersion: version,
      baseVersion: defenderBaseOf(version),
      engineVersion: engine ?? '1.1.26110.6',
    );

/// גוף הקבצים בשרת המדומה אינו EXE; הבדיקה עצמה נבחנת בבדיקות המתקין.
class _PassVerifier extends DefenderVerifier {
  @override
  Future<DefenderCheck> check(
    String path, {
    required String fileName,
    required String version,
    bool strict = true,
  }) async =>
      const DefenderCheck();
}

class _FakeScanner extends DefenderScanner {
  DefenderScanOutcome outcome = const DefenderScanClean();
  String? target;
  bool cancelled = false;

  @override
  Future<DefenderScanOutcome> scan(String target) async {
    this.target = target;
    return outcome;
  }

  @override
  void cancel() => cancelled = true;
}

class _GatedMirror extends DefenderMirror {
  _GatedMirror(String dir) : super(defenderDir: dir);

  final gate = Completer<void>();
  Object? removeError;
  int loads = 0;
  bool removed = false;

  @override
  Future<void> sync({
    required Set<DefenderArch> archs,
    required int refreshDays,
    required bool Function() isCancelled,
    void Function(DefenderArch arch)? onResolving,
    void Function(DefenderArch arch, DefenderPart part)? onDownloading,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  }) =>
      gate.future;

  @override
  Future<DefenderMetadata?> load() async {
    loads++;
    return null;
  }

  @override
  Future<void> remove() async {
    if (removeError case final error?) throw error;
    removed = true;
  }
}

class _FlakyLoadMirror extends DefenderMirror {
  _FlakyLoadMirror(String dir) : super(defenderDir: dir);
  int loads = 0;

  @override
  Future<DefenderMetadata?> load() async {
    if (++loads == 1) throw StateError('first load fails');
    return null;
  }
}

class _ThrowingMirror extends DefenderMirror {
  _ThrowingMirror(String dir, this.error) : super(defenderDir: dir);
  final Object error;

  @override
  Future<void> sync({
    required Set<DefenderArch> archs,
    required int refreshDays,
    required bool Function() isCancelled,
    void Function(DefenderArch arch)? onResolving,
    void Function(DefenderArch arch, DefenderPart part)? onDownloading,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  }) async =>
      throw error;
}

Future<http.Response> _serve(http.Request request, {bool fail = false}) async {
  final u = request.url;
  if (u.host == 'go.microsoft.com') {
    return http.Response('', 302, headers: {
      'location': Uri.https(
        'definitionupdates.microsoft.com',
        '/packages',
        u.queryParameters,
      ).toString(),
    });
  }
  if (u.path == '/packages') {
    final arch = u.queryParameters['arch']!;
    final wire = arch == 'x64' ? 'amd64' : arch;
    if (u.queryParameters.containsKey('avdelta')) {
      return http.Response('', 302, headers: {
        'location': '/packages/content/mpam-d.exe?packageType=Signatures'
            '&packageVersion=1.465.67.0&arch=$wire',
      });
    }
    return http.Response('', 302, headers: {
      'location': '/packages/content/mpam-fe.exe?packageType=Signatures'
          '&packageVersion=1.465.64.0&arch=${arch == 'x64' ? 'amd64' : arch}'
          '&engineVersion=1.1.26110.6',
    });
  }
  if (fail) return http.Response('no', 500);
  return http.Response.bytes(
    List.filled(u.path.endsWith('mpam-d.exe') ? 100 : 1000, 7),
    200,
  );
}

void main() {
  late Directory temp;
  late String root;
  late _FakeInstaller installer;
  late _FakeScanner scanner;
  late bool failDownload;
  late DefenderModuleController controller;

  const enabled = AppSettings(defenderUpdates: true);

  DefenderModuleController build({
    bool windows = true,
    OtzariaArch arch = OtzariaArch.x64,
    DefenderMirror? mirror,
  }) =>
      DefenderModuleController(
        mirrorRootDir: root,
        isWindows: windows,
        machineArch: () => arch,
        installer: installer,
        scanner: scanner,
        mirror: mirror ??
            DefenderMirror(
              defenderDir: p.join(root, 'defender'),
              verifier: _PassVerifier(),
              httpClient: MockClient(
                (request) => _serve(request, fail: failDownload),
              ),
            ),
      );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('defender-controller-test');
    root = p.join(temp.path, 'mirror');
    installer = _FakeInstaller();
    scanner = _FakeScanner();
    failDownload = false;
    controller = build();
  });

  tearDown(() async {
    controller.dispose();
    await deleteTempDir(temp);
  });

  bool never() => false;

  test('mirrorDirs הוא תיקיית defender', () {
    expect(controller.mirrorDirs, [p.join(root, 'defender')]);
  });

  test('isDue: כבוי — לא; מופעל בלי חבילה — כן; אחרי הורדה — פעם ביום',
      () async {
    expect(controller.isDue(const AppSettings()), isFalse);
    await controller.ensureLoaded();
    expect(controller.isDue(enabled), isTrue);

    await controller.download(enabled, isCancelled: never);
    expect(controller.downloadFailed, isFalse);

    expect(controller.isDue(enabled), isFalse);
    expect(
      controller.isDue(enabled,
          now: DateTime.now().add(const Duration(days: 1))),
      isTrue,
    );
    expect(
      controller.isDue(
        const AppSettings(defenderUpdates: true, defenderArm64: true),
      ),
      isTrue,
    );
  });

  test('download מצליחה: התקדמות, מצב וחבילה נטענת', () async {
    final fractions = <double?>[];
    var downloadingSeen = false;
    controller.addListener(() {
      downloadingSeen |= controller.isDownloading;
      fractions.add(controller.downloadFraction);
    });
    controller.progress.addListener(() {});

    await controller.download(enabled, isCancelled: never);

    expect(downloadingSeen, isTrue);
    expect(controller.isDownloading, isFalse);
    expect(controller.downloadError, isNull);
    expect(controller.downloadCause, isNull);
    expect(controller.storageFull, isFalse);
    expect(controller.downloadFraction, isNull);
    expect(controller.hasAnyPackage, isTrue);
    expect(controller.packageForThisMachine?.version, '1.465.64.0');
    expect(
        fractions.whereType<double>().every((f) => f >= 0 && f <= 1), isTrue);
  });

  test('downloadBytesEstimate: מלאה רק כשחסרה, גם אחרי המרווח', () async {
    await controller.ensureLoaded();
    expect(
      controller.downloadBytesEstimate(enabled),
      DefenderModuleController.assumedPackageBytes,
    );

    await controller.download(enabled, isCancelled: never);
    expect(controller.downloadBytesEstimate(enabled), 100);
    expect(controller.downloadRunBytes, 1100, reason: 'מלאה ועדכון יומי');

    // המרווח עבר (הורדה מלאה "כל יום"), אבל אין בסיס או מנוע חדש.
    final file = File(p.join(root, 'defender', 'defender.json'));
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    ((json['packages'] as Map)['x64'] as Map)['downloadedAt'] =
        DateTime.utc(2020).toIso8601String();
    await file.writeAsString(jsonEncode(json));
    await controller.load();
    expect(controller.downloadBytesEstimate(enabled), 100);

    // בסיס חדש כבר נראה בבדיקה קודמת: עכשיו המלאה באמת צפויה.
    ((json['packages'] as Map)['x64'] as Map)['deltaFrozen'] = true;
    await file.writeAsString(jsonEncode(json));
    await controller.load();
    expect(controller.downloadBytesEstimate(enabled), 1000);
    expect(
      controller.downloadBytesEstimate(
        enabled.copyWith(defenderRefreshDays: 1 << 20),
      ),
      100,
    );

    await controller.download(enabled, isCancelled: never);
    expect(controller.downloadFailed, isFalse);
    expect(controller.downloadRunBytes, 0, reason: 'אין חדש, לא ירד דבר');
    expect(
      controller.downloadBytesEstimate(
        const AppSettings(defenderUpdates: true, defenderArm64: true),
      ),
      100 + DefenderModuleController.assumedPackageBytes,
    );
  });

  test('download שנכשלת: downloadFailed, טקסט וסיבה, בלי זריקה', () async {
    failDownload = true;
    await controller.download(enabled, isCancelled: never);

    expect(controller.downloadFailed, isTrue);
    expect(controller.downloadError, isNotEmpty);
    expect(controller.downloadCause, isNotNull);
    expect(controller.storageFull, isFalse);
    expect(controller.isDownloading, isFalse);
  });

  test('כונן מלא מסומן storageFull', () async {
    final full = build(
      mirror: _ThrowingMirror(
        p.join(root, 'defender'),
        const StorageFullException(dir: r'E:\'),
      ),
    );
    addTearDown(full.dispose);
    await full.download(enabled, isCancelled: never);

    expect(full.downloadFailed, isTrue);
    expect(full.storageFull, isTrue);
  });

  test('ביטול אינו נחשב כשל', () async {
    var stop = false;
    final cancelling = build(
      mirror: _ThrowingMirror(
        p.join(root, 'defender'),
        const DefenderCancelled(),
      ),
    );
    addTearDown(cancelling.dispose);
    stop = true;
    await cancelling.download(enabled, isCancelled: () => stop);

    expect(cancelling.downloadFailed, isFalse);
    expect(cancelling.isDownloading, isFalse);
  });

  test('לפני טעינה אסינכרונית: isDue שקרי ו-downloadBytesEstimate אפס', () {
    expect(controller.isDue(enabled), isFalse);
    expect(controller.downloadBytesEstimate(enabled), 0);
  });

  test('ensureLoaded קוראת את הכונן פעם אחת, גם כשקוראים לה במקביל', () async {
    final mirror = _GatedMirror(p.join(root, 'defender'));
    final c = build(mirror: mirror);
    addTearDown(c.dispose);

    await Future.wait([c.ensureLoaded(), c.ensureLoaded()]);
    await c.ensureLoaded();

    expect(mirror.loads, 1);
    expect(c.isDue(enabled), isTrue);
  });

  test('ensureLoaded שנכשלה אינה נשמרת: הקריאה הבאה מנסה שוב', () async {
    final mirror = _FlakyLoadMirror(p.join(root, 'defender'));
    final c = build(mirror: mirror);
    addTearDown(c.dispose);

    await expectLater(c.ensureLoaded(), throwsA(isA<StateError>()));
    expect(c.isDue(enabled), isFalse);
    await c.ensureLoaded();

    expect(mirror.loads, 2);
    expect(c.isDue(enabled), isTrue);
  });

  test('load מסמנת את המטא-דאטה כנטענת', () async {
    await controller.load();
    expect(controller.isDue(enabled), isTrue);
  });

  test('בזמן הורדה: עדכון נדחה בהודעה, ומחיקה זורקת שגיאה מסוגה', () async {
    final mirror = _GatedMirror(p.join(root, 'defender'));
    final c = build(mirror: mirror);
    addTearDown(c.dispose);
    final download = c.download(enabled, isCancelled: never);
    expect(c.isDownloading, isTrue);

    final outcome = await c.applyFromDrive();
    expect(outcome, isA<DefenderApplyFailed>());
    expect(
      (outcome as DefenderApplyFailed).message,
      AppL10n.strings.defender.applyBlockedBusy,
    );
    await expectLater(
      c.removeFromDrive(),
      throwsA(isA<DefenderDriveBusy>()),
    );
    expect(mirror.removed, isFalse);
    expect(c.isRemoving, isFalse);

    mirror.gate.complete();
    await download;
  });

  test('download מוותרת בשקט בזמן מחיקה', () async {
    final mirror = _GatedMirror(p.join(root, 'defender'));
    final c = build(mirror: mirror);
    addTearDown(c.dispose);
    c.isRemoving = true;

    await c.download(enabled, isCancelled: never);

    expect(c.isDownloading, isFalse);
    expect(c.downloadError, isNull);
    expect(mirror.gate.isCompleted, isFalse);
  });

  test('removeFromDrive מודיעה למאזינים גם כשהמחיקה נכשלת', () async {
    final mirror = _GatedMirror(p.join(root, 'defender'))
      ..removeError = const FileSystemException('locked');
    final c = build(mirror: mirror);
    addTearDown(c.dispose);
    final states = <bool>[];
    c.addListener(() => states.add(c.isRemoving));

    await expectLater(c.removeFromDrive(), throwsA(isA<FileSystemException>()));

    expect(states, [true, false]);
    expect(c.isRemoving, isFalse);
  });

  test('dispose מבטל סריקה רצה', () {
    final c = build();
    c.dispose();
    expect(scanner.cancelled, isTrue);
  });

  test('removeFromDrive מוחק ומאפס', () async {
    await controller.download(enabled, isCancelled: never);
    await controller.removeFromDrive();

    expect(Directory(p.join(root, 'defender')).existsSync(), isFalse);
    expect(controller.hasAnyPackage, isFalse);
    expect(controller.isDue(enabled), isTrue);
  });

  group('הצד המנותק', () {
    setUp(() async {
      await controller.download(
        const AppSettings(defenderUpdates: true, defenderArm64: true),
        isCancelled: never,
      );
    });

    List<DefenderStepKind> kinds() =>
        [for (final s in controller.applyPlan!.steps) s.kind];

    test('התוכנית לפי מצב המחשב: בסיס ישן, אותו בסיס, מעודכן, לא ידוע',
        () async {
      installer.machine = _state('1.400.0.0');
      await controller.load();
      expect(controller.installedVersion, '1.400.0.0');
      expect(controller.driveIsNewer, isTrue);
      expect(kinds(), [DefenderStepKind.full, DefenderStepKind.delta]);

      installer.machine = _state('1.465.10.0');
      await controller.load();
      expect(kinds(), [DefenderStepKind.delta]);
      expect(controller.driveIsNewer, isTrue);

      installer.machine = _state('1.465.67.0');
      await controller.load();
      expect(controller.driveIsNewer, isFalse);
      expect(controller.applyPlan!.isCurrent, isTrue);

      installer.machine = null;
      await controller.load();
      expect(controller.driveIsNewer, isTrue);
      expect(kinds(), [DefenderStepKind.full, DefenderStepKind.delta]);
    });

    test('הגרסה העדכנית בכונן היא של העדכון היומי', () async {
      expect(controller.packageForThisMachine!.newestVersion, '1.465.67.0');
      expect(controller.deltaFrozen, isFalse);
    });

    test('בוחר את חבילת ה-arm64 במחשב arm64', () async {
      final arm = build(arch: OtzariaArch.arm64);
      addTearDown(arm.dispose);
      await arm.load();
      expect(arm.packageForThisMachine?.arch, DefenderArch.arm64);
    });

    test('מחוץ לווינדוס: אין חבילה ואין עדכון', () async {
      final other = build(windows: false);
      addTearDown(other.dispose);
      installer.machine = _state('1.0.0.0');
      await other.load();

      expect(other.hasAnyPackage, isTrue);
      expect(other.packageForThisMachine, isNull);
      expect(other.installedVersion, isNull);
      expect(other.driveIsNewer, isFalse);
      expect(await other.applyFromDrive(), isA<DefenderApplyFailed>());
    });

    test('בזמן עדכון: מחיקה מהכונן זורקת שגיאה מסוגה', () async {
      installer
        ..machine = _state('1.400.0.0')
        ..outcome = const DefenderUpdated('1.465.67.0', [])
        ..applyGate = Completer<void>();
      await controller.load();
      final applying = controller.applyFromDrive();
      await pumpEventQueue();
      expect(controller.isApplying, isTrue);

      await expectLater(
        controller.removeFromDrive(),
        throwsA(isA<DefenderDriveBusy>()),
      );
      expect(controller.isRemoving, isFalse);

      installer.applyGate!.complete();
      expect(await applying, isA<DefenderUpdated>());
    });

    test('התוכנית קבועה עד סוף הריצה, ומתחלפת רק בגיבוי', () async {
      installer
        ..machine = _state('1.400.0.0')
        ..outcome = const DefenderUpdated('1.465.67.0', [])
        ..applyGate = Completer<void>();
      await controller.load();
      final applying = controller.applyFromDrive();
      await pumpEventQueue();
      expect(controller.applyIsFull, isTrue);

      // המלאה כבר חלה, והדף נפתח שוב באמצע.
      installer.machine = _state('1.465.67.0');
      await controller.load();
      expect(controller.applyIsFull, isTrue);
      expect(controller.driveIsNewer, isTrue);

      final plan = installer.appliedPlan!;
      installer.onFallback!(
        DefenderApplyPlan(steps: [plan.steps.last], package: plan.package),
      );
      expect(controller.applyIsFull, isFalse);

      installer.applyGate!.complete();
      await applying;
      expect(controller.driveIsNewer, isFalse);
    });

    test('תוצאה ישנה נעלמת כשהמצב השתנה מאז', () async {
      installer
        ..machine = _state('1.400.0.0')
        ..machineAfter = _state('1.465.67.0')
        ..outcome = const DefenderUpdated('1.465.67.0', []);
      await controller.load();
      await controller.applyFromDrive();
      await controller.load();
      expect(controller.lastApply, isA<DefenderUpdated>());

      installer.machine = _state('1.400.0.0');
      await controller.load();
      expect(controller.lastApply, isNull);

      installer
        ..machineAfter = null
        ..outcome = const DefenderApplyFailed('x');
      await controller.applyFromDrive();
      await controller.load();
      expect(controller.lastApply, isA<DefenderApplyFailed>());
      installer.machine = _state('1.465.67.0');
      await controller.load();
      expect(controller.lastApply, isNull, reason: 'עודכן מחוץ לתוכנה');
    });

    test('applyFromDrive מעבירה למתקין את הקובץ שבכונן ומרעננת גרסה', () async {
      installer
        ..machine = _state('1.400.0.0')
        ..machineAfter = _state('1.465.67.0')
        ..outcome = const DefenderUpdated('1.465.67.0', []);
      await controller.load();

      final applying = <bool>[];
      controller.addListener(() => applying.add(controller.isApplying));
      final outcome = await controller.applyFromDrive();

      expect(outcome, isA<DefenderUpdated>());
      expect(controller.lastApply, same(outcome));
      expect(applying, contains(true));
      expect(controller.isApplying, isFalse);
      final steps = installer.appliedPlan!.steps;
      expect(steps.map((s) => s.kind), [
        DefenderStepKind.full,
        DefenderStepKind.delta,
      ]);
      expect(
        steps.first.sourcePath,
        p.join(root, 'defender', 'files', 'x64', '1.465.64.0', 'mpam-fe.exe'),
      );
      expect(
        steps.last.sourcePath,
        p.join(root, 'defender', 'files', 'x64', '1.465.67.0', 'mpam-d.exe'),
      );
      expect(controller.installedVersion, '1.465.67.0');
      expect(controller.driveIsNewer, isFalse);
    });

    test('שירות Defender עצור: העדכון לא מורץ, ואחרי הפעלה — מותר', () async {
      installer.machine = _state('1.400.0.0').withService(false);
      await controller.load();
      expect(controller.serviceStopped, isTrue);

      final blocked = await controller.applyFromDrive();
      expect(blocked, isA<DefenderApplyFailed>());
      expect(installer.appliedPlan, isNull);

      final flags = <bool>[];
      controller.addListener(() => flags.add(controller.isStartingService));
      expect(await controller.startService(), isA<DefenderServiceStarted>());
      expect(flags, [true, false]);
      expect(controller.serviceStopped, isFalse);
      expect(installer.serviceStarts, 1);
    });

    test('הפעלת השירות נכשלה — התוצאה חוזרת והמצב נקרא מחדש', () async {
      installer
        ..machine = _state('1.400.0.0').withService(false)
        ..serviceOutcome = const DefenderServiceFailed(1058);
      await controller.load();
      final outcome = await controller.startService();
      expect((outcome as DefenderServiceFailed).exitCode, 1058);
      expect(controller.serviceStopped, isTrue);
      expect(controller.isStartingService, isFalse);
    });

    test('ימים מאז העדכון במחשב, לפי ימי לוח מקומיים', () async {
      installer.machine = DefenderMachineState(
        signatureVersion: '1.400.0.0',
        appliedAt: DateTime(2026, 12, 9, 23, 50),
      );
      await controller.load();
      expect(
          controller.daysSinceApplied(now: DateTime(2026, 12, 12, 0, 10)), 3);
      installer.machine = _state('1.400.0.0');
      await controller.load();
      expect(controller.daysSinceApplied(), isNull);
    });

    test('שעון מפגר מזוהה רק מול מועד חתימה, ומעבר ליום', () async {
      final signed = DateTime.utc(2026, 12, 22, 13);
      await controller.load();
      expect(controller.clockIsBehind(now: DateTime.utc(2009)), isFalse,
          reason: 'כונן ישן, בלי מועד חתימה');

      final file = File(p.join(root, 'defender', 'defender.json'));
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      ((json['packages'] as Map)['x64'] as Map)['signedAt'] =
          signed.toIso8601String();
      await file.writeAsString(jsonEncode(json));
      await controller.load();

      bool behind(Duration offset) =>
          controller.clockIsBehind(now: signed.add(offset));
      expect(behind(const Duration(days: 3)), isFalse);
      expect(behind(const Duration(hours: -20)), isFalse);
      expect(behind(const Duration(days: -2)), isTrue);
    });

    test('כל ניסיון עדכון נרשם ביומן עם קוד היציאה והגרסאות', () async {
      final log = await AppLogger.init(root);
      addTearDown(AppLogger.resetForTest);
      installer
        ..machine = _state('1.400.0.0')
        ..outcome = const DefenderApplyFailed('boom', exitCode: 7);
      await controller.load();
      await controller.applyFromDrive();
      await log.flush();

      final text =
          await File(p.join(root, 'logs', 'launcher.log')).readAsString();
      expect(text, contains('failed (exit=7): boom'));
      expect(text, contains(RegExp(r'took=\d+s')));
      expect(text, contains('before: sig=1.400.0.0'));
      expect(text, contains('drive=1.465.67.0'));
    });

    test('applyFromDrive לא זורקת כשהמתקין זורק', () async {
      final throwing = _ThrowingInstaller();
      final c = DefenderModuleController(
        mirrorRootDir: root,
        isWindows: true,
        machineArch: () => OtzariaArch.x64,
        installer: throwing,
        scanner: scanner,
      );
      addTearDown(c.dispose);
      await c.load();
      expect(await c.applyFromDrive(), isA<DefenderApplyFailed>());
      expect(c.isApplying, isFalse);
    });
  });

  test('applyFromDrive בלי חבילה — כישלון בלי הרצה', () async {
    await controller.load();
    final outcome = await controller.applyFromDrive();
    expect(outcome, isA<DefenderApplyFailed>());
    expect(installer.appliedPlan, isNull);
  });

  test('scan מעבירה את התוצאה ומסמנת isScanning; cancelScan מבטלת', () async {
    scanner.outcome = const DefenderScanThreats('EICAR');
    final states = <bool>[];
    controller.addListener(() => states.add(controller.isScanning));

    final outcome = await controller.scan(r'E:\');

    expect(outcome, isA<DefenderScanThreats>());
    expect(scanner.target, r'E:\');
    expect(states, [true, false]);
    controller.cancelScan();
    expect(scanner.cancelled, isTrue);
  });

  test('scanTargetFor', () {
    expect(DefenderModuleController.scanTargetFor(r'E:\x\y'), r'E:\');
    expect(
      DefenderModuleController.scanTargetFor(r'\\nas\share\OtzariaData'),
      r'\\nas\share\OtzariaData',
    );
  });
}

class _ThrowingInstaller extends DefenderInstaller {
  @override
  Future<DefenderMachineState?> machineState() async => null;

  @override
  Future<DefenderApplyOutcome> apply(
    DefenderApplyPlan plan, {
    void Function(DefenderApplyPlan plan)? onFallback,
  }) async =>
      throw StateError('boom');
}
