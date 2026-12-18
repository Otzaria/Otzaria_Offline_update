import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sandbox.dart';

const String _systemExe = r'C:\Windows\System32\notepad.exe';

class _Running extends RunningOtzariaLocator {
  const _Running(this.running);

  final bool running;

  @override
  Future<RunningOtzariaProbe> probe() async =>
      (isRunning: running, launchPath: null);
}

class _Registry extends WindowsInstallRegistry {
  const _Registry(this.dirs);

  final List<String> dirs;

  @override
  Future<List<String>> otzariaInstallDirs() async => dirs;
}

/// גרסה קבועה במקום ProductVersion של ה-exe.
class _FixedVersion implements InstalledVersionReader {
  const _FixedVersion(this.version);

  final String version;

  @override
  String? readVersion(String launchPath) => version;
}

class _Launcher extends OtzariaLauncher {
  final List<String?> uris = [];
  final List<String> paths = [];

  @override
  Future<void> launch(String launchPath, {String? withUri}) async {
    paths.add(launchPath);
    uris.add(withUri);
  }
}

void main() {
  sandboxRealDataRoot();

  late Directory temp;
  late Directory installDir;
  late Directory dataRoot;
  late String dataDir;
  late _Launcher launcher;

  setUp(() {
    // notepad.exe stands in for Otzaria; the groups that need it are Windows-only.
    if (!Platform.isWindows) return;
    temp = Directory.systemTemp.createTempSync('mirror-update-mgr-');
    dataDir = p.join(temp.path, 'OtzariaData');
    installDir = Directory(p.join(temp.path, 'install'))
      ..createSync(recursive: true);
    File(_systemExe).copySync(p.join(installDir.path, 'otzaria.exe'));
    File(p.join(installDir.path, 'portable.marker')).writeAsStringSync('');
    dataRoot = Directory(p.join(installDir.path, 'otzaria_data'))..createSync();
    launcher = _Launcher();
  });

  tearDown(() async {
    if (!Platform.isWindows) return;
    for (var i = 0; i < 5; i++) {
      try {
        temp.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  OtzariaManager manager({
    bool running = false,
    LibraryMirrorUpdateTiming timing = const LibraryMirrorUpdateTiming(),
    String? data,
    OtzariaTargetPlatform platform = OtzariaTargetPlatform.windows,
    Future<bool> Function(String mirrorRoot)? isMirrorIndexReady,
    InstalledVersionReader? versionReader,
  }) {
    final m = OtzariaManager(
      dataDir: data ?? dataDir,
      platform: platform,
      isMirrorIndexReady: isMirrorIndexReady,
      versionReader: versionReader,
      environment: const {},
      runningLocator: _Running(running),
      installRegistry: _Registry([installDir.path]),
      launcher: launcher,
      mirrorUpdateTiming: timing,
    );
    addTearDown(m.dispose);
    return m;
  }

  void writeIndex() {
    Directory(p.join(dataDir, 'mirror')).createSync(recursive: true);
    File(p.join(dataDir, 'mirror', otzariaMirrorIndexFileName))
        .writeAsStringSync('{}');
  }

  void writeCaps(Map<String, Object?> caps) =>
      File(p.join(dataRoot.path, OtzariaCapabilities.fileName))
          .writeAsStringSync(jsonEncode(caps));

  group('התנאי למסלול החדש', () {
    test('יכולת >= 1 ואינדקס בכונן — כן', () async {
      writeIndex();
      writeCaps({'libraryUpdateFromMirror': 1});

      expect(await manager().canUpdateLibraryFromMirror(), isTrue);
    });

    test('בלי אינדקס בכונן — לא', () async {
      writeCaps({'libraryUpdateFromMirror': 1});

      expect(await manager().canUpdateLibraryFromMirror(), isFalse);
    });

    test('אין יכולת, או 0, או קובץ חסר — לא', () async {
      writeIndex();
      expect(await manager().canUpdateLibraryFromMirror(), isFalse);

      writeCaps({'libraryUpdateFromMirror': 0});
      expect(await manager().canUpdateLibraryFromMirror(), isFalse);

      writeCaps({'pluginInstallResults': 1});
      expect(await manager().canUpdateLibraryFromMirror(), isFalse);
    });

    test('קובץ היכולות של קובץ הרצה אחר אינו הוכחה', () async {
      writeIndex();
      writeCaps({
        'libraryUpdateFromMirror': 1,
        'exePath': p.join(temp.path, 'elsewhere', 'otzaria.exe'),
      });

      expect(await manager().canUpdateLibraryFromMirror(), isFalse);
    });

    test('גרסת exe עם `+build` זהה לגרסה שאוצריא כתבה עם hotfix — כן',
        () async {
      writeIndex();
      writeCaps({
        'libraryUpdateFromMirror': 1,
        'appVersion': '0.9.98.3',
        'buildNumber': 99803,
      });

      final m = manager(versionReader: const _FixedVersion('0.9.98+99803'));

      expect(await m.canUpdateLibraryFromMirror(), isTrue);
    });

    test('exe עם hotfix נמוך מזה שאוצריא כתבה — לא', () async {
      writeIndex();
      writeCaps({'libraryUpdateFromMirror': 1, 'appVersion': '0.9.98.3'});

      final m = manager(versionReader: const _FixedVersion('0.9.98+99801'));

      expect(await m.canUpdateLibraryFromMirror(), isFalse);
    });

    test('קובץ יכולות של אוצריא חדשה מהמותקנת — לא (הורדת גרסה)', () async {
      writeIndex();
      writeCaps({'libraryUpdateFromMirror': 1, 'appVersion': '99.0.0'});

      expect(await manager().canUpdateLibraryFromMirror(), isFalse);
    });

    test('תיקיית נתונים ב-UNC — לא: אוצריא דורשת אות כונן', () async {
      writeCaps({'libraryUpdateFromMirror': 1});
      String? asked;

      final m = manager(
        data: r'\\server\share\OtzariaData',
        isMirrorIndexReady: (root) async {
          asked = root;
          return true;
        },
      );

      expect(await m.canUpdateLibraryFromMirror(), isFalse);
      expect(asked, isNull);
    });

    test('האינדקס נבדק דרך התפר, בשורש המראה המוחלט', () async {
      writeCaps({'libraryUpdateFromMirror': 1});
      final asked = <String>[];

      final ready = manager(isMirrorIndexReady: (root) async {
        asked.add(root);
        return true;
      });
      expect(await ready.canUpdateLibraryFromMirror(), isTrue);
      expect(asked, [p.absolute(p.join(dataDir, 'mirror'))]);

      final stale = manager(isMirrorIndexReady: (_) async => false);
      expect(await stale.canUpdateLibraryFromMirror(), isFalse);
    });

    test('אין אוצריא מותקנת — לא', () async {
      writeIndex();
      File(p.join(installDir.path, 'otzaria.exe')).deleteSync();

      expect(await manager().canUpdateLibraryFromMirror(), isFalse);
    });
  }, testOn: 'windows');

  group('המסירה והמעקב', () {
    test('הקישור נמסר לקובץ ההרצה, עם נתיב המראה ומזהה שחוזר בתוצאות',
        () async {
      writeIndex();
      writeCaps({'libraryUpdateFromMirror': 1});
      final m = manager();
      await m.checkForUpdate();

      final handoff = await m.requestLibraryUpdateFromMirror();

      expect(launcher.paths, [p.join(installDir.path, 'otzaria.exe')]);
      final uri = Uri.parse(launcher.uris.single!);
      expect(uri.host, 'library');
      expect(uri.path, '/update-from-mirror');
      expect(
        uri.queryParameters['path'],
        p.absolute(p.join(dataDir, 'mirror')),
      );
      expect(uri.queryParameters['request'], handoff.requestId);
      expect(handoff.dataRoot, dataRoot.path);
    });

    test('הכנת רשומה עמידה מסתיימת לפני שהקישור נמסר', () async {
      final m = manager();
      await m.checkForUpdate();
      final ready = Completer<LibraryMirrorHandoff>();
      final gate = Completer<void>();
      final run =
          m.requestLibraryUpdateFromMirror(beforeLaunch: (handoff) async {
        ready.complete(handoff);
        await gate.future;
      });
      final prepared = await ready.future;
      expect(launcher.uris, isEmpty);
      gate.complete();
      expect(await run, same(prepared));
      expect(launcher.uris, hasLength(1));
    });

    test('כשל בהכנת הרשומה אינו מפעיל את אוצריא', () async {
      final m = manager();
      await m.checkForUpdate();
      await expectLater(
        m.requestLibraryUpdateFromMirror(beforeLaunch: (_) async {
          throw const FileSystemException('cannot persist pending handoff');
        }),
        throwsA(isA<FileSystemException>()),
      );
      expect(launcher.uris, isEmpty);
    });

    test('התוצאה נקראת מקובץ התוצאות של שורש הנתונים, גם בהתקנה ניידת',
        () async {
      final m = manager(
        timing: const LibraryMirrorUpdateTiming(
          pollInterval: Duration(milliseconds: 10),
        ),
      );
      await m.checkForUpdate();
      final handoff = await m.requestLibraryUpdateFromMirror(requestId: 'rq1');
      final file =
          File(p.join(dataRoot.path, LibraryMirrorUpdateResults.fileName));
      String line(String outcome, bool final_) => jsonEncode({
            'request': 'rq1',
            'outcome': outcome,
            'final': final_,
            'message': null,
            'at': DateTime.now().toUtc().toIso8601String(),
          });
      final seen = <String>[];

      Future<void>.delayed(const Duration(milliseconds: 60), () {
        file.writeAsStringSync('${line('started', false)}\n');
      });
      Future<void>.delayed(const Duration(milliseconds: 150), () {
        file.writeAsStringSync(
          '${line('started', false)}\n${line('completed', true)}\n',
        );
      });

      final result = await m.watchLibraryUpdateFromMirror(
        handoff,
        onReport: (r) => seen.add(r.outcomeName),
      );

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, LibraryMirrorOutcome.completed);
      expect(seen, ['started', 'completed']);
    });

    test('בלי התקנה מזוהה אין למי למסור', () async {
      File(p.join(installDir.path, 'otzaria.exe')).deleteSync();

      await expectLater(
        manager().requestLibraryUpdateFromMirror,
        throwsA(isA<StateError>()),
      );
      expect(launcher.uris, isEmpty);
    });

    test('השורה האחרונה נקראת בלי להמתין', () async {
      final m = manager();
      await m.checkForUpdate();
      final handoff = await m.requestLibraryUpdateFromMirror(requestId: 'rq2');
      expect(await m.lastLibraryUpdateReport(handoff), isNull);

      File(p.join(dataRoot.path, LibraryMirrorUpdateResults.fileName))
          .writeAsStringSync('${jsonEncode({
            'request': 'rq2',
            'outcome': 'completed',
            'final': true,
            'message': null,
            'at': DateTime.now().toUtc().toIso8601String(),
          })}\n');

      final report = await m.lastLibraryUpdateReport(handoff);
      expect(report?.outcome, LibraryMirrorOutcome.completed);
    });
  }, testOn: 'windows');

  test('macOS — לא, גם עם יכולת ואינדקס: אוצריא דורשת נתיב Windows', () async {
    final dir = Directory.systemTemp.createTempSync('mirror-update-mac-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final m = OtzariaManager(
      dataDir: p.join(dir.path, 'OtzariaData'),
      platform: OtzariaTargetPlatform.macos,
      environment: const {},
      runningLocator: const _Running(false),
      launcher: _Launcher(),
      isMirrorIndexReady: (_) async => true,
    );
    addTearDown(m.dispose);

    expect(await m.canUpdateLibraryFromMirror(), isFalse);
    // On Windows the temp path has a drive letter, so only the platform says no.
  }, testOn: 'windows');
}
