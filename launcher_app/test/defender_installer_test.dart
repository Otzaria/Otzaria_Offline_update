import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/defender/defender_installer.dart';
import 'package:launcher_app/src/defender/defender_models.dart';
import 'package:launcher_app/src/defender/defender_scanner.dart';
import 'package:launcher_app/src/defender/defender_signature.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'test_support.dart';

String _reg({
  String? version,
  String? base,
  String? engine,
  String applied = '0100',
}) =>
    '\r\nHKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Windows '
    'Defender\\Signature Updates\r\n'
    '${version == null ? '' : '    AVSignatureVersion    REG_SZ    $version\r\n'}'
    '    AVSignatureApplied    REG_BINARY    $applied\r\n'
    '${base == null ? '' : '    AVSignatureBaseVersion    REG_SZ    $base\r\n'}'
    '${engine == null ? '' : '    EngineVersion    REG_SZ    $engine\r\n'}'
    '\r\n';

String _sc(int state, String name) => '\r\nSERVICE_NAME: WinDefend \r\n'
    '        TYPE               : 10  WIN32_OWN_PROCESS  \r\n'
    '        STATE              : $state  $name \r\n'
    '        WIN32_EXIT_CODE    : 0  (0x0)\r\n';

/// `FILETIME` כפי ש-reg.exe מדפיס `REG_BINARY`: 8 בתים, little-endian.
String _fileTimeHex(DateTime at) {
  var ticks = (at.toUtc().microsecondsSinceEpoch + 11644473600000000) * 10;
  final out = StringBuffer();
  for (var i = 0; i < 8; i++) {
    out.write((ticks & 0xff).toRadixString(16).padLeft(2, '0').toUpperCase());
    ticks >>= 8;
  }
  return out.toString();
}

class _FakeProcess implements Process {
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  bool killed = false;

  void finish(int code, {String out = '', String err = ''}) {
    if (out.isNotEmpty) _stdout.add(utf8.encode(out));
    if (err.isNotEmpty) _stderr.add(utf8.encode(err));
    _stdout.close();
    _stderr.close();
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => 1;
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    finish(1);
    return true;
  }
}

void main() {
  late Directory temp;
  late Directory tempRoot;
  late String fullSource;
  late String deltaSource;
  late DefenderPackage package;
  late DefenderApplyPlan plan;
  late String? mVersion;
  late String? mBase;
  late String? mEngine;
  late Map<String, DefenderSignatureReport> signatures;
  late bool probeThrows;
  late int elevatedExit;
  late bool fullEffective;
  late bool deltaEffective;
  late int deltaFailures;
  late bool elevatedThrows;
  late List<({String exe, List<String> args, bool raw})> elevated;
  late List<String> probed;
  late int regReads;
  late int lagReads;
  late void Function()? pending;
  late int scQueryExit;
  late int scQueries;
  late String scQueryOut;

  const fullVersion = '1.465.64.0';
  const deltaVersion = '1.465.67.0';
  const engine = '1.1.26110.6';
  const subject = 'CN=Microsoft Corporation, O=Microsoft Corporation, '
      'L=Redmond, S=Washington, C=US';
  const root = 'CN=Microsoft Root Certificate Authority 2010, '
      'O=Microsoft Corporation, L=Redmond, S=Washington, C=US';
  DefenderSignatureReport good(String name, String version) =>
      DefenderSignatureReport(
        trustResult: 0,
        subject: subject,
        root: root,
        originalFilename: name,
        fileVersion: version,
      );

  Future<ProcessResult> fakeProcess(String exe, List<String> args) async {
    if (exe.toLowerCase().endsWith('sc.exe')) {
      scQueries++;
      return ProcessResult(4, scQueryExit, scQueryOut, '');
    }
    expect(exe.toLowerCase(), endsWith('reg.exe'));
    regReads++;
    if (pending != null) {
      if (lagReads > 0) {
        lagReads--;
      } else {
        pending!();
        pending = null;
      }
    }
    return ProcessResult(
      1,
      0,
      _reg(version: mVersion, base: mBase, engine: mEngine),
      '',
    );
  }

  DefenderVerifier verifier() => DefenderVerifier(
        isWindows: true,
        probe: (path) async {
          probed.add(path);
          if (probeThrows) throw StateError('wintrust.dll');
          return signatures[p.basename(path)]!;
        },
      );

  DefenderInstaller build({
    Directory? root,
    DefenderElevatedRunner? runElevated,
    int settleAttempts = 20,
    int? fullSettleAttempts,
  }) =>
      DefenderInstaller(
        tempRoot: root ?? tempRoot,
        environment: const {'SystemRoot': r'C:\Windows'},
        verifier: verifier(),
        settleAttempts: settleAttempts,
        fullSettleAttempts: fullSettleAttempts ?? settleAttempts,
        settleDelay: Duration.zero,
        runProcess: (exe, args, {environment}) => fakeProcess(exe, args),
        runElevated: runElevated ??
            (exe, args, {rawLastArgument = false}) async {
              elevated.add((exe: exe, args: args, raw: rawLastArgument));
              if (elevatedThrows) throw StateError('boom');
              final targets = exe.toLowerCase().endsWith('cmd.exe')
                  ? [
                      for (final m
                          in RegExp(r'/wait "([^"]+)"').allMatches(args.last))
                        m.group(1)!,
                    ]
                  : [exe];
              for (final path in targets) {
                expect(File(path).existsSync(), isTrue);
                expect(p.isWithin(root?.path ?? tempRoot.path, path), isTrue);
              }
              if (elevatedExit != 0) {
                return ProcessResult(3, elevatedExit, '', '');
              }
              final effects = <void Function()>[];
              for (final path in targets) {
                if (p.basename(path) == 'mpam-fe.exe' && fullEffective) {
                  effects.add(() {
                    mBase = '1.465.0.0';
                    mEngine = engine;
                    mVersion = fullVersion;
                  });
                }
                if (p.basename(path) == 'mpam-d.exe') {
                  if (deltaFailures > 0) {
                    deltaFailures--;
                  } else if (deltaEffective) {
                    effects.add(() => mVersion = deltaVersion);
                  }
                }
              }
              void apply() {
                for (final effect in effects) {
                  effect();
                }
              }

              if (lagReads > 0) {
                pending = apply;
              } else {
                apply();
              }
              return ProcessResult(3, 0, '', '');
            },
      );

  Future<DefenderApplyPlan> planFor({
    String? version,
    String? base,
    String? engineVersion,
  }) async {
    mVersion = version;
    mBase = base;
    mEngine = engineVersion;
    final state = await build().machineState();
    return DefenderApplyPlan.build(
      package: package,
      machine: state,
      defenderDir: temp.path,
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('defender-installer-test');
    tempRoot = await Directory(p.join(temp.path, 'tmp')).create();
    final full = utf8.encode('MZ mpam full payload');
    final delta = utf8.encode('MZ mpam delta');
    fullSource = p.join(temp.path, 'files', 'x64', fullVersion, 'mpam-fe.exe');
    deltaSource = p.join(temp.path, 'files', 'x64', deltaVersion, 'mpam-d.exe');
    await Directory(p.dirname(fullSource)).create(recursive: true);
    await Directory(p.dirname(deltaSource)).create(recursive: true);
    await File(fullSource).writeAsBytes(full);
    await File(deltaSource).writeAsBytes(delta);
    package = DefenderPackage(
      arch: DefenderArch.x64,
      version: fullVersion,
      engineVersion: engine,
      file: 'files/x64/$fullVersion/mpam-fe.exe',
      sizeBytes: full.length,
      sha256: sha256.convert(full).toString(),
      downloadedAt: DateTime.utc(2026, 12, 12),
      delta: DefenderDelta(
        version: deltaVersion,
        file: 'files/x64/$deltaVersion/mpam-d.exe',
        sizeBytes: delta.length,
        sha256: sha256.convert(delta).toString(),
        downloadedAt: DateTime.utc(2026, 12, 12),
      ),
    );
    signatures = {
      'mpam-fe.exe': good('mpam-fe.exe', fullVersion),
      'mpam-d.exe': good('mpam-d.exe', deltaVersion),
    };
    probeThrows = false;
    elevatedExit = 0;
    elevatedThrows = false;
    fullEffective = true;
    deltaEffective = true;
    deltaFailures = 0;
    elevated = [];
    probed = [];
    regReads = 0;
    lagReads = 0;
    pending = null;
    scQueryExit = 0;
    scQueries = 0;
    scQueryOut = _sc(4, 'RUNNING');
    plan = await planFor(version: '1.400.0.0', base: '1.400.0.0');
  });

  tearDown(() => deleteTempDir(temp));

  void expectTempClean() {
    expect(tempRoot.listSync(), isEmpty);
  }

  List<DefenderStepKind> kinds(DefenderApplyPlan plan) =>
      [for (final s in plan.steps) s.kind];

  test('ההרצה כמנהל היא בלי חלון: `cmd` היה משאיר חלון שחור ריק', () {
    final source =
        File('lib/src/defender/defender_installer.dart').readAsStringSync();
    expect(
      RegExp(r'ElevatedProcess\.run\([^;]*hidden: true').hasMatch(source),
      isTrue,
    );
    expect('ElevatedProcess.run('.allMatches(source), hasLength(1));
  });

  group('reg.exe', () {
    test('מפרש גרסה, בסיס ומנוע מפלט אחד', () {
      final state = DefenderInstaller.parseRegState(
        _reg(version: fullVersion, base: '1.465.0.0', engine: engine),
      );
      expect(state.signatureVersion, fullVersion);
      expect(state.baseVersion, '1.465.0.0');
      expect(state.engineVersion, engine);
    });

    test('ערך שחסר או אינו גרסה — null, והבסיס נגזר מהגרסה', () {
      final state = DefenderInstaller.parseRegState(
        '    AVSignatureVersion    REG_SZ    garbage\n'
        '    EngineVersion    REG_SZ    $engine\n',
      );
      expect(state.signatureVersion, isNull);
      expect(state.baseVersion, isNull);
      final derived = DefenderInstaller.parseRegState(
        _reg(version: fullVersion),
      );
      expect(derived.effectiveBase, '1.465.0.0');
      expect(DefenderInstaller.parseRegState('ERROR').effectiveBase, isNull);
    });

    test('machineState: כשל בהרצה או קוד יציאה שגוי — null', () async {
      final failing = DefenderInstaller(
        runProcess: (_, __, {environment}) async =>
            ProcessResult(1, 1, '', 'not found'),
      );
      expect(await failing.machineState(), isNull);
      final missing = DefenderInstaller(
        runProcess: (_, __, {environment}) async =>
            throw const ProcessException('reg.exe', []),
      );
      expect(await missing.machineState(), isNull);
    });

    test('שאילתה אחת על המפתח, בלי /v, ועוד אחת על השירות', () async {
      final seen = <String, List<String>>{};
      final installer = DefenderInstaller(
        environment: const {'SystemRoot': r'C:\Windows'},
        runProcess: (exe, args, {environment}) async {
          seen[p.windows.basename(exe)] = args;
          return ProcessResult(
            1,
            0,
            exe.endsWith('sc.exe')
                ? _sc(4, 'RUNNING')
                : _reg(version: fullVersion),
            '',
          );
        },
      );
      final state = await installer.machineState();
      expect(seen['reg.exe'], [
        'query',
        r'HKLM\SOFTWARE\Microsoft\Windows Defender\Signature Updates',
      ]);
      expect(seen['sc.exe'], ['query', 'WinDefend']);
      expect(state!.serviceRunning, isTrue);
    });

    test('מצב השירות: רץ, עצור, חסר, ופלט לא מוכר', () async {
      expect(DefenderInstaller.parseServiceRunning(_sc(4, 'RUNNING')), isTrue);
      expect(DefenderInstaller.parseServiceRunning(_sc(1, 'STOPPED')), isFalse);
      expect(
          DefenderInstaller.parseServiceRunning('Access is denied.'), isNull);
      expect(
        DefenderInstaller.parseServiceRunning(_sc(2, 'START_PENDING')),
        isNull,
        reason: 'מיד אחרי הפעלת המחשב — לא "כבוי"',
      );

      scQueryOut = _sc(1, 'STOPPED');
      expect((await build().machineState())!.serviceRunning, isFalse);
      scQueryExit = 1060;
      scQueryOut = '[SC] EnumQueryServicesStatus:OpenService FAILED 1060';
      expect((await build().machineState())!.serviceRunning, isFalse);
      scQueryExit = 5;
      expect((await build().machineState())!.serviceRunning, isNull);
    });

    test('AVSignatureApplied: FILETIME הופך לתאריך, ערך קצר או ריק — null', () {
      final at = DateTime.utc(2026, 12, 6, 7, 30);
      expect(
        DefenderInstaller.parseRegState(
          _reg(version: fullVersion, applied: _fileTimeHex(at)),
        ).appliedAt,
        at,
      );
      expect(
        DefenderInstaller.parseRegState(_reg(version: fullVersion)).appliedAt,
        isNull,
      );
      expect(
        DefenderInstaller.parseRegState(
          _reg(version: fullVersion, applied: '0' * 16),
        ).appliedAt,
        isNull,
      );
    });
  });

  group('תוכנית העדכון', () {
    test('מצב לא ידוע — חבילה מלאה ועדכון יומי', () async {
      mVersion = null;
      final unknown = DefenderApplyPlan.build(
        package: package,
        machine: null,
        defenderDir: temp.path,
      );
      expect(kinds(unknown), [DefenderStepKind.full, DefenderStepKind.delta]);
    });

    test('נתיב שבורח מהתיקייה — השלב נשמט, בלי נפילה לנתיב הגולמי', () {
      final escaping = DefenderPackage(
        arch: DefenderArch.x64,
        version: fullVersion,
        engineVersion: engine,
        file: '../evil/mpam-fe.exe',
        sizeBytes: 1,
        sha256: 'a' * 64,
        downloadedAt: DateTime.utc(2026, 12, 12),
        delta: package.delta,
      );
      final built = DefenderApplyPlan.build(
        package: escaping,
        machine: null,
        defenderDir: temp.path,
      );
      // המחשב צריך את המלאה, ועדכון יומי לבדו לא היה חל עליו.
      expect(kinds(built), isEmpty);
    });

    test('בסיס ישן — חבילה מלאה ועדכון יומי', () async {
      final p1 = await planFor(
        version: '1.464.20.0',
        base: '1.464.0.0',
        engineVersion: engine,
      );
      expect(kinds(p1), [DefenderStepKind.full, DefenderStepKind.delta]);
    });

    test('מנוע ישן — חבילה מלאה ועדכון יומי', () async {
      final p1 = await planFor(
        version: '1.465.10.0',
        base: '1.465.0.0',
        engineVersion: '1.1.26100.1',
      );
      expect(kinds(p1), [DefenderStepKind.full, DefenderStepKind.delta]);
    });

    test('current signatures still need the newer engine', () async {
      final built = await planFor(
        version: deltaVersion,
        base: '1.465.0.0',
        engineVersion: '1.1.26100.1',
      );
      expect(kinds(built), [DefenderStepKind.full, DefenderStepKind.delta]);
      expect(await build().apply(built), isA<DefenderUpdated>());
      expect(mEngine, engine);
    });

    test('a newer installed signature set is never downgraded for the engine',
        () async {
      final built = await planFor(
        version: '1.465.99.0',
        base: '1.465.0.0',
        engineVersion: '1.1.26100.1',
      );
      expect(built.isCurrent, isTrue);
    });

    test('אותו בסיס וגרסה ישנה יותר — עדכון יומי בלבד', () async {
      final p1 = await planFor(
        version: '1.465.10.0',
        base: '1.465.0.0',
        engineVersion: engine,
      );
      expect(kinds(p1), [DefenderStepKind.delta]);
    });

    test('מעודכן — אין שלבים', () async {
      final p1 = await planFor(
        version: deltaVersion,
        base: '1.465.0.0',
        engineVersion: engine,
      );
      expect(p1.isCurrent, isTrue);
      final newer = await planFor(
        version: '1.465.99.0',
        base: '1.465.0.0',
        engineVersion: engine,
      );
      expect(newer.isCurrent, isTrue);
    });

    test('בלי עדכון יומי בכונן — חבילה מלאה בלבד', () async {
      package = package.copyWith(clearDelta: true);
      final p1 = await planFor(
        version: '1.465.10.0',
        base: '1.465.0.0',
        engineVersion: engine,
      );
      expect(kinds(p1), [DefenderStepKind.full]);
      final current = await planFor(
        version: fullVersion,
        base: '1.465.0.0',
        engineVersion: engine,
      );
      expect(current.isCurrent, isTrue);
    });

    test('בלי בסיס ברישום — נגזר מהגרסה', () async {
      final p1 = await planFor(version: '1.465.10.0', engineVersion: engine);
      expect(kinds(p1), [DefenderStepKind.delta]);
    });
  });

  group('apply', () {
    test('מלאה ויומי: חלון הרשאה אחד דרך cmd, ושתי תוצאות', () async {
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderUpdated>());
      final updated = outcome as DefenderUpdated;
      expect(updated.version, deltaVersion);
      expect(updated.results.map((r) => r.applied), [true, true]);
      expect(elevated, hasLength(1));
      final call = elevated.single;
      expect(call.exe, r'C:\Windows\System32\cmd.exe');
      expect(call.raw, isTrue);
      final full = probed[0];
      final delta = probed[1];
      expect(call.args, [
        '/d',
        '/s',
        '/c',
        '"start "" /wait "$full" -q & start "" /wait "$delta" -q"',
      ]);
      expectTempClean();
    });

    test('עדכון יומי בלבד: הרצה ישירה בלי cmd', () async {
      plan = await planFor(
        version: '1.465.10.0',
        base: '1.465.0.0',
        engineVersion: engine,
      );
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderUpdated>());
      expect(elevated, hasLength(1));
      expect(p.basename(elevated.single.exe), 'mpam-d.exe');
      expect(elevated.single.args, ['-q']);
      expectTempClean();
    });

    test('נתיב זמני עם תו מיוחד של cmd — חלון הרשאה לכל שלב', () async {
      final root = await Directory(p.join(temp.path, 'a&b')).create();
      final outcome = await build(root: root).apply(plan);

      expect(outcome, isA<DefenderUpdated>());
      expect(elevated.map((c) => p.basename(c.exe)), [
        'mpam-fe.exe',
        'mpam-d.exe',
      ]);
      expect(elevated.every((c) => !c.raw && c.args.join() == '-q'), isTrue);
      expect(root.listSync(), isEmpty);
    });

    test('כל שלב נבדק לפני שמשהו רץ: חתימה פסולה ביומי — גם המלאה לא רצה',
        () async {
      signatures['mpam-d.exe'] =
          const DefenderSignatureReport(trustResult: 0x800B0100);
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderSignatureInvalid>());
      expect(probed, hasLength(2));
      expect(elevated, isEmpty);
      expectTempClean();
    });

    test('sha שונה ביומי — פגום, ושום דבר לא רץ', () async {
      await File(deltaSource).writeAsString('tampered!!');
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderDamaged>());
      expect(elevated, isEmpty);
      expectTempClean();
    });

    test('קובץ שאינו EXE (דף חסימה) — נדחה בלי לשאול את Windows', () async {
      final html = utf8.encode('<html>blocked</html>');
      await File(fullSource).writeAsBytes(html);
      package = DefenderPackage(
        arch: DefenderArch.x64,
        version: fullVersion,
        engineVersion: engine,
        file: package.file,
        sizeBytes: html.length,
        sha256: sha256.convert(html).toString(),
        downloadedAt: package.downloadedAt,
        delta: package.delta,
      );
      plan = await planFor(version: '1.400.0.0', base: '1.400.0.0');
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderSignatureInvalid>());
      expect(
        (outcome as DefenderSignatureInvalid).message,
        AppL10n.strings.defender.notExecutable,
      );
      expect(probed, isEmpty);
      expect(elevated, isEmpty);
    });

    test('כבר מעודכן — לא מעתיק ולא מריץ', () async {
      plan = await planFor(
        version: deltaVersion,
        base: '1.465.0.0',
        engineVersion: engine,
      );
      final outcome = await build().apply(plan);
      expect(outcome, isA<DefenderAlreadyCurrent>());
      expect(
          (outcome as DefenderAlreadyCurrent).installedVersion, deltaVersion);
      expect(probed, isEmpty);
      expect(elevated, isEmpty);
    });

    test('קובץ מקור חסר — כישלון והניקוי רץ', () async {
      await File(deltaSource).delete();
      final outcome = await build().apply(plan);
      expect(outcome, isA<DefenderApplyFailed>());
      expect(elevated, isEmpty);
      expectTempClean();
    });

    DefenderSignatureReport report({
      int trust = 0,
      String? signer = subject,
      String? chainRoot = root,
      String? name = 'mpam-fe.exe',
      String? version = fullVersion,
    }) =>
        DefenderSignatureReport(
          trustResult: trust,
          subject: signer,
          root: chainRoot,
          originalFilename: name,
          fileVersion: version,
        );
    final badSignatures = <String, DefenderSignatureReport>{
      'לא חתום': report(trust: 0x800B0100),
      'נחתם ושונה אחר כך': report(trust: 0x80096010),
      'חותם אחר': report(signer: 'CN=Evil, O=Evil Ltd'),
      'כתב חותם שמזייף את ה-CN': report(
        signer: 'CN=Evil, O=Microsoft Corporation, L=Redmond, S=Washington, '
            'C=US',
      ),
      'חותם חסר': report(signer: null),
      'שורש שאינו של מיקרוסופט': report(chainRoot: 'CN=Evil Root CA, O=Evil'),
      'שורש חסר (אין תעודה בשרשרת)': report(chainRoot: null),
      'חותם שדומה בשם':
          report(signer: 'CN=X, O=Microsoft Corporation Fake, C=US'),
      'שם קובץ מקורי אחר': report(name: 'mpam-d.exe'),
      'בלי שם קובץ מקורי': report(name: null),
      'גרסת קובץ אחרת': report(version: '1.465.63.0'),
      'בלי גרסת קובץ': report(version: null),
    };
    for (final entry in badSignatures.entries) {
      test('חתימה לא תקינה (${entry.key}) — לא מריץ', () async {
        signatures['mpam-fe.exe'] = entry.value;
        final outcome = await build().apply(plan);

        expect(outcome, isA<DefenderSignatureInvalid>());
        expect(elevated, isEmpty);
        expectTempClean();
      });
    }

    test('גרסה ישנה עם אותו בסיס ומנוע — המלאה לא נחשבת כחלה', () async {
      package = package.copyWith(clearDelta: true);
      plan = await planFor(version: '1.400.0.0', base: '1.400.0.0');
      expect(kinds(plan), [DefenderStepKind.full]);
      fullEffective = false;
      mBase = '1.465.0.0';
      mEngine = engine;
      mVersion = '1.465.10.0';

      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderApplyFailed>());
      expect(
        (outcome as DefenderApplyFailed).results.map((r) => r.applied),
        [false],
      );
    });

    test('סירוב בחלון השני בהרצה לפי שלבים — הודעה ייעודית, הראשון חל',
        () async {
      final root = await Directory(p.join(temp.path, 'a&b')).create();
      var calls = 0;
      final installer = build(
        root: root,
        runElevated: (exe, args, {rawLastArgument = false}) async {
          calls++;
          if (calls == 2) {
            return ProcessResult(3, ElevatedProcess.cancelledCode, '', '');
          }
          mBase = '1.465.0.0';
          mEngine = engine;
          mVersion = fullVersion;
          return ProcessResult(3, 0, '', '');
        },
      );

      final outcome = await installer.apply(plan);

      expect(outcome, isA<DefenderApplyFailed>());
      final failed = outcome as DefenderApplyFailed;
      expect(failed.results.map((r) => r.applied), [true, false]);
      expect(failed.message, AppL10n.strings.defender.laterStepCancelled);
      expect(calls, 2);
    });

    test('הבדיקה של Windows לא זמינה — לא מריץ', () async {
      probeThrows = true;
      final outcome = await build().apply(plan);
      expect(outcome, isA<DefenderSignatureInvalid>());
      expect(
        (outcome as DefenderSignatureInvalid).message,
        AppL10n.strings.defender.signatureCheckUnavailable,
      );
      expect(elevated, isEmpty);
      expectTempClean();
    });

    test('סירוב ב-UAC — declined, ושום דבר לא רץ', () async {
      elevatedExit = ElevatedProcess.cancelledCode;
      final outcome = await build().apply(plan);
      expect(outcome, isA<DefenderDeclined>());
      expectTempClean();
    });

    test('סירוב בחלון הראשון בהרצה לפי שלבים — declined, בלי שלב שני',
        () async {
      elevatedExit = ElevatedProcess.cancelledCode;
      final root = await Directory(p.join(temp.path, 'a&b')).create();
      expect(await build(root: root).apply(plan), isA<DefenderDeclined>());
      expect(elevated, hasLength(1));
    });

    test('תוצאה לכל שלב מקריאה חוזרת של הרישום', () async {
      deltaEffective = false;
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderApplyFailed>());
      final failed = outcome as DefenderApplyFailed;
      expect(failed.results.map((r) => r.step.kind), [
        DefenderStepKind.full,
        DefenderStepKind.delta,
      ]);
      expect(failed.results.map((r) => r.applied), [true, false]);
      expectTempClean();
    });

    test('המלאה לא חלה — כישלון עם קוד היציאה', () async {
      fullEffective = false;
      deltaEffective = false;
      elevatedExit = 7;
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderApplyFailed>());
      final failed = outcome as DefenderApplyFailed;
      expect(failed.exitCode, 7);
      expect(failed.results.map((r) => r.applied), [false, false]);
      expectTempClean();
    });

    test('חריג בהפעלה המורמת — כישלון והניקוי רץ', () async {
      elevatedThrows = true;
      expect(await build().apply(plan), isA<DefenderApplyFailed>());
      expectTempClean();
    });

    test('הרישום מתעדכן באיחור — קורא שוב ומצליח', () async {
      lagReads = 3;
      final outcome = await build().apply(plan);

      expect(outcome, isA<DefenderUpdated>());
      expect(regReads, 1 + 4, reason: 'תוכנית אחת, ואז ארבע קריאות אחרי');
    });

    test('הרישום לא התעדכן גם אחרי ההמתנה — כישלון', () async {
      fullEffective = false;
      deltaEffective = false;
      final outcome = await build(settleAttempts: 5).apply(plan);

      expect(outcome, isA<DefenderApplyFailed>());
      expect(regReads, 1 + 1 + 5);
    });

    test('חבילה מלאה שנטענת לאט — ההמתנה הארוכה מספיקה', () async {
      lagReads = 60;
      final outcome = await build(fullSettleAttempts: 120).apply(plan);
      expect(outcome, isA<DefenderUpdated>());
    });

    test('ברירת המחדל מחכה לחבילה מלאה דקה שלמה', () {
      final real = DefenderInstaller(verifier: verifier());
      expect(
        real.settleDelay * real.fullSettleAttempts,
        greaterThanOrEqualTo(const Duration(minutes: 1)),
      );
    });

    test(
      'העותק שנבדק נעול לשינוי, למחיקה ולהחלפה עד סוף ההרצה',
      () async {
        final attempts = <String>[];
        await build(
          runElevated: (exe, args, {rawLastArgument = false}) async {
            final copy = File(
              RegExp(r'/wait "([^"]+)"').firstMatch(args.last)!.group(1)!,
            );
            for (final (name, action) in [
              ('write', () => copy.writeAsStringSync('evil')),
              ('delete', copy.deleteSync),
              ('rename', () => copy.renameSync('${copy.path}.x')),
              ('moveDir', () => copy.parent.renameSync('${copy.parent.path}x')),
            ]) {
              try {
                action();
                attempts.add(name);
              } on FileSystemException catch (_) {}
            }
            expect(copy.readAsStringSync(), startsWith('MZ'));
            return ProcessResult(1, 1, '', '');
          },
        ).apply(plan);
        expect(attempts, isEmpty);
        expectTempClean();
      },
      skip: !Platform.isWindows,
    );

    for (final (code, inconclusive) in [
      (0x80096010, false),
      (0x800B0100, false),
      (0x800B0111, false),
      (0x800B010C, false),
      (0x800B0101, true),
      (0x800B0109, true),
      (-2146762486, true),
    ]) {
      final hex = DefenderVerifier.hresult(code);
      test('קוד $hex: בדיקה שלא הוכרעה=$inconclusive, ולא מורצת', () async {
        signatures['mpam-fe.exe'] = DefenderSignatureReport(trustResult: code);
        final outcome = await build().apply(plan);
        expect(
            (outcome as DefenderSignatureInvalid).inconclusive, inconclusive);
        expect(elevated, isEmpty);
      });
    }

    test('השגיאה המדויקת והסכומים הבודקים נרשמים ביומן', () async {
      final log = await AppLogger.init(temp.path);
      addTearDown(AppLogger.resetForTest);
      signatures['mpam-fe.exe'] =
          const DefenderSignatureReport(trustResult: 0x800B0101);
      await build().apply(plan);
      await File(fullSource).writeAsString('tampered!!');
      await build().apply(plan);
      await log.flush();

      final text =
          await File(p.join(temp.path, 'logs', 'launcher.log')).readAsString();
      expect(text, contains('0x800B0101'));
      expect(text, contains('clock='));
      expect(
        text,
        contains('sha256=${sha256.convert(utf8.encode('tampered!!'))}'),
      );
    });

    test('קוד יציאה שאינו 0 — קריאה אחת, בלי המתנה', () async {
      elevatedExit = 7;
      await build().apply(plan);
      expect(regReads, 1 + 1);
    });

    group('גיבוי: מלאה ויומי כשהיומי לבדו לא חל', () {
      setUp(() async {
        plan = await planFor(
          version: '1.465.10.0',
          base: '1.465.0.0',
          engineVersion: engine,
        );
        regReads = 0;
      });

      test('התוכנית מציעה גיבוי רק כשהמלאה חדשה ממה שמותקן', () async {
        expect(kinds(plan), [DefenderStepKind.delta]);
        expect(plan.fallback!.map((s) => s.kind), [
          DefenderStepKind.full,
          DefenderStepKind.delta,
        ]);
        final newerThanFull = await planFor(
          version: '1.465.65.0',
          base: '1.465.0.0',
          engineVersion: engine,
        );
        expect(kinds(newerThanFull), [DefenderStepKind.delta]);
        expect(newerThanFull.fallback, isNull);
        final full = await planFor(version: '1.400.0.0', base: '1.400.0.0');
        expect(full.fallback, isNull);
      });

      test('היומי נכשל — מלאה ויומי בחלון נוסף, והצלחה', () async {
        deltaFailures = 1;
        final fallbacks = <DefenderApplyPlan>[];
        final outcome = await build(settleAttempts: 0)
            .apply(plan, onFallback: fallbacks.add);

        expect(fallbacks.single.needsFull, isTrue);
        expect(outcome, isA<DefenderUpdated>());
        expect(
          (outcome as DefenderUpdated).results.map((r) => r.step.kind),
          [DefenderStepKind.full, DefenderStepKind.delta],
        );
        expect(elevated, hasLength(2));
        expect(p.basename(elevated.first.exe), 'mpam-d.exe');
        expect(p.windows.basename(elevated.last.exe), 'cmd.exe');
        expectTempClean();
      });

      test('הגיבוי נדחה בחלון ההרשאה — הכישלון הראשון חוזר', () async {
        deltaFailures = 1;
        var calls = 0;
        final installer = build(
          settleAttempts: 0,
          runElevated: (exe, args, {rawLastArgument = false}) async {
            calls++;
            return ProcessResult(
              3,
              calls == 1 ? 0 : ElevatedProcess.cancelledCode,
              '',
              '',
            );
          },
        );
        final outcome = await installer.apply(plan);

        expect(outcome, isA<DefenderApplyFailed>());
        expect(
          (outcome as DefenderApplyFailed).results.map((r) => r.step.kind),
          [DefenderStepKind.delta],
        );
        expect(calls, 2);
      });

      test('החבילה המלאה פגומה בגיבוי — התוצאה היא הפגם, והיא לא רצה',
          () async {
        deltaFailures = 1;
        await File(fullSource).writeAsString('MZ tampered');
        final outcome = await build(settleAttempts: 0).apply(plan);

        expect(outcome, isA<DefenderDamaged>());
        expect(elevated, hasLength(1));
        expect(p.basename(elevated.single.exe), 'mpam-d.exe');
        expectTempClean();
      });

      test('כשל לפני הרצה (העתקה) — בלי גיבוי', () async {
        await File(deltaSource).delete();
        final outcome = await build().apply(plan);

        expect(outcome, isA<DefenderApplyFailed>());
        expect((outcome as DefenderApplyFailed).results, isEmpty);
        expect(elevated, isEmpty);
      });

      test('סירוב בחלון הראשון — בלי גיבוי', () async {
        elevatedExit = ElevatedProcess.cancelledCode;
        expect(await build().apply(plan), isA<DefenderDeclined>());
        expect(elevated, hasLength(1));
      });
    });
  });

  group('startService', () {
    late List<List<String>> starts;
    late int startExit;
    late bool startsService;

    DefenderInstaller service() => build(
          settleAttempts: 2,
          runElevated: (exe, args, {rawLastArgument = false}) async {
            expect(exe, r'C:\Windows\System32\sc.exe');
            starts.add(args);
            if (startsService) scQueryOut = _sc(4, 'RUNNING');
            return ProcessResult(5, startExit, '', '');
          },
        );

    setUp(() {
      starts = [];
      startExit = 0;
      startsService = true;
      scQueries = 0;
      scQueryOut = _sc(1, 'STOPPED');
    });

    test('מופעל אחרי חלון הרשאה, ומחכה שירוץ', () async {
      expect(await service().startService(), isA<DefenderServiceStarted>());
      expect(starts, [
        ['start', 'WinDefend'],
      ]);
    });

    test('נדחה בחלון ההרשאה', () async {
      startExit = ElevatedProcess.cancelledCode;
      startsService = false;
      expect(await service().startService(), isA<DefenderServiceDeclined>());
    });

    test('sc נכשל בקוד ודאי — כישלון מיד, בלי לחכות', () async {
      startExit = 1058;
      startsService = false;
      final outcome = await service().startService();
      expect(outcome, isA<DefenderServiceFailed>());
      expect((outcome as DefenderServiceFailed).exitCode, 1058);
      expect(scQueries, 0);
    });

    test('sc הצליח אבל השירות לא עלה — כישלון אחרי ההמתנה', () async {
      startsService = false;
      final outcome = await service().startService();
      expect(outcome, isA<DefenderServiceFailed>());
      expect(scQueries, 3);
    });

    test('כבר פועל (1056) — הצלחה', () async {
      startExit = 1056;
      expect(await service().startService(), isA<DefenderServiceStarted>());
    });

    test('חריג בהפעלה — כישלון בלי קוד', () async {
      final installer = build(
        runElevated: (_, __, {rawLastArgument = false}) async =>
            throw StateError('boom'),
      );
      final outcome = await installer.startService();
      expect((outcome as DefenderServiceFailed).exitCode, isNull);
    });
  });

  group('DefenderVerifier', () {
    late String exe;

    setUp(() async {
      exe = p.join(temp.path, 'mpam-fe.exe');
      await File(exe).writeAsBytes(utf8.encode('MZ payload'));
    });

    test('קובץ תקין עובר; הגרסה מושווית מספרית', () async {
      expect(
        await verifier()
            .verify(exe, fileName: 'mpam-fe.exe', version: '1.465.64'),
        isNull,
      );
    });

    test('שם מקורי חדש מתקבל לפי התיאור, אבל מלאה ויומי לא מתחלפות', () async {
      Future<String?> verifyNamed(String name, String? description) {
        signatures['mpam-fe.exe'] = DefenderSignatureReport(
          trustResult: 0,
          subject: subject,
          root: root,
          originalFilename: name,
          fileDescription: description,
          fileVersion: fullVersion,
        );
        return verifier()
            .verify(exe, fileName: 'mpam-fe.exe', version: fullVersion);
      }

      const description = DefenderVerifier.packageDescription;
      expect(await verifyNamed('renamed.exe', description), isNull);
      expect(await verifyNamed('mpam-d.exe', description), isNotNull);
      expect(
        await verifyNamed('MsMpEng.exe', 'Antimalware Service Executable'),
        isNotNull,
      );
    });

    test('בדיקה שלא רצה: נדחית כברירת מחדל, ומתקבלת כשלא קשיח', () async {
      final broken = DefenderVerifier(
        isWindows: true,
        probe: (_) async => throw StateError('wintrust.dll'),
      );
      expect(
        await broken.verify(exe, fileName: 'mpam-fe.exe', version: fullVersion),
        AppL10n.strings.defender.signatureCheckUnavailable,
      );
      expect(
        await broken.verify(
          exe,
          fileName: 'mpam-fe.exe',
          version: fullVersion,
          strict: false,
        ),
        isNull,
      );
      final html = p.join(temp.path, 'page.exe');
      await File(html).writeAsString('<html>');
      expect(
        await broken.verify(
          html,
          fileName: 'mpam-fe.exe',
          version: fullVersion,
          strict: false,
        ),
        AppL10n.strings.defender.notExecutable,
      );
    });

    test('מחוץ ל-Windows נבדקת רק כותרת ה-EXE', () async {
      final outside = DefenderVerifier(
        isWindows: false,
        probe: (_) async => throw StateError('לא אמור לרוץ'),
      );
      expect(
        await outside.verify(exe,
            fileName: 'mpam-fe.exe', version: fullVersion),
        isNull,
      );
      final html = p.join(temp.path, 'page.exe');
      await File(html).writeAsString('<!DOCTYPE html>');
      expect(
        await outside.verify(html,
            fileName: 'mpam-fe.exe', version: fullVersion),
        AppL10n.strings.defender.notExecutable,
      );
      expect(
        await outside.verify(
          p.join(temp.path, 'missing.exe'),
          fileName: 'mpam-fe.exe',
          version: fullVersion,
        ),
        AppL10n.strings.defender.notExecutable,
      );
    });

    test('קוד הכישלון של Windows מוצג בהקסה', () {
      expect(DefenderVerifier.hresult(0x800B0100), '0x800B0100');
      expect(DefenderVerifier.hresult(-2146762496), '0x800B0100');
    });

    test(
      'בדיקה אמיתית ב-Windows: קובץ לא חתום נדחה',
      () async {
        final outcome = await DefenderVerifier().verify(
          exe,
          fileName: 'mpam-fe.exe',
          version: fullVersion,
        );
        expect(outcome, isNotNull);
        expect(
            outcome, isNot(AppL10n.strings.defender.signatureCheckUnavailable));
      },
      skip: !Platform.isWindows,
    );
  });

  group('DefenderScanner', () {
    late Map<String, String> env;

    Future<void> mpCmd(String relative) async {
      final file = File(p.join(temp.path, relative));
      await file.create(recursive: true);
    }

    setUp(() {
      env = {
        'ProgramData': p.join(temp.path, 'pd'),
        'ProgramFiles': p.join(temp.path, 'pf'),
      };
    });

    DefenderScanner scanner(_FakeProcess process, [List<String>? args]) =>
        DefenderScanner(
          environment: env,
          start: (exe, arguments) async {
            args?.addAll([exe, ...arguments]);
            return process;
          },
        );

    String platform(String v) =>
        'pd/Microsoft/Windows Defender/Platform/$v/MpCmdRun.exe';

    test('בוחר את תיקיית הפלטפורמה החדשה ביותר מספרית', () async {
      await mpCmd(platform('4.18.9.0-0'));
      await mpCmd(platform('4.18.10.0-0'));
      await mpCmd('pf/Windows Defender/MpCmdRun.exe');
      expect(
        await scanner(_FakeProcess()).locate(),
        p.normalize(p.join(temp.path, platform('4.18.10.0-0'))),
      );
    });

    test('נופל לתיקיית Program Files, ואחרת null', () async {
      expect(await scanner(_FakeProcess()).locate(), isNull);
      await mpCmd('pf/Windows Defender/MpCmdRun.exe');
      expect(
        await scanner(_FakeProcess()).locate(),
        p.normalize(p.join(temp.path, 'pf/Windows Defender/MpCmdRun.exe')),
      );
    });

    test('ביטול לפני ש-locate חוזרת — cancelled, בלי להפעיל תהליך', () async {
      await mpCmd(platform('4.18.1.0-0'));
      var started = false;
      final scan = DefenderScanner(
        environment: env,
        start: (exe, arguments) async {
          started = true;
          return _FakeProcess();
        },
      );

      final future = scan.scan(r'E:\');
      scan.cancel();

      expect(await future, isA<DefenderScanCancelled>());
      expect(started, isFalse);
    });

    test('אין MpCmdRun — unavailable', () async {
      expect(
        await scanner(_FakeProcess()).scan(r'E:\'),
        isA<DefenderScanUnavailable>(),
      );
    });

    test('יציאה 0 — נקי, עם הארגומנטים הנכונים', () async {
      await mpCmd(platform('4.18.1.0-0'));
      final process = _FakeProcess();
      final args = <String>[];
      final future = scanner(process, args).scan(r'E:\');
      await Future<void>.delayed(Duration.zero);
      process.finish(0, out: 'Scanning E:\\ found no threats.\n');

      expect(await future, isA<DefenderScanClean>());
      expect(args.skip(1), ['-Scan', '-ScanType', '3', '-File', r'E:\']);
    });

    test('יציאה 2 — איומים, עם שורות הפלט האחרונות', () async {
      await mpCmd(platform('4.18.1.0-0'));
      final process = _FakeProcess();
      final future = scanner(process).scan(r'E:\');
      await Future<void>.delayed(Duration.zero);
      process.finish(2, out: 'Threat  : Virus:DOS/EICAR\nResources: E:\\x\n');

      final outcome = await future;
      expect(outcome, isA<DefenderScanThreats>());
      expect((outcome as DefenderScanThreats).details, contains('EICAR'));
    });

    test('קוד יציאה אחר — failed', () async {
      await mpCmd(platform('4.18.1.0-0'));
      final process = _FakeProcess();
      final future = scanner(process).scan(r'E:\');
      await Future<void>.delayed(Duration.zero);
      process.finish(5);
      expect(await future, isA<DefenderScanFailed>());
    });

    test('הפעלה נכשלת — failed', () async {
      await mpCmd(platform('4.18.1.0-0'));
      final failing = DefenderScanner(
        environment: env,
        start: (_, __) async => throw const ProcessException('x', []),
      );
      expect(await failing.scan(r'E:\'), isA<DefenderScanFailed>());
    });

    test('ביטול הורג את התהליך ומחזיר cancelled', () async {
      await mpCmd(platform('4.18.1.0-0'));
      final process = _FakeProcess();
      final s = scanner(process);
      final future = s.scan(r'E:\');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      s.cancel();

      expect(await future, isA<DefenderScanCancelled>());
      expect(process.killed, isTrue);
    });

    test('יעד הסריקה: שורש הכונן, ו-UNC כמו שהוא', () {
      expect(DefenderScanner.scanTargetFor(r'E:\x\y'), r'E:\');
      expect(DefenderScanner.scanTargetFor('e:/x/y'), r'e:\');
      expect(
        DefenderScanner.scanTargetFor(r'\\server\share\OtzariaData'),
        r'\\server\share\OtzariaData',
      );
    });
  });
}
