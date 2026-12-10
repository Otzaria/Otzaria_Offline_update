import 'dart:io';

import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sandbox.dart';

void main() {
  sandboxRealDataRoot();

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('otzaria-detect-test-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  OtzariaManager managerFor(
    _CountingRegistry registry, {
    OtzariaLauncher launcher = const OtzariaLauncher(),
  }) {
    final manager = OtzariaManager(
      dataDir: p.join(root.path, 'data'),
      platform: OtzariaTargetPlatform.windows,
      environment: {'LOCALAPPDATA': p.join(root.path, 'local')},
      runningLocator: const _NotRunning(),
      installRegistry: registry,
      launcher: launcher,
      versionReader: const _FileContentVersionReader(),
    );
    addTearDown(manager.dispose);
    return manager;
  }

  test('ההתקנה הישנה ב-%LOCALAPPDATA%\\Programs\\אוצריא מזוהה', () async {
    final dir = Directory(p.join(root.path, 'local', 'Programs', 'אוצריא'))
      ..createSync(recursive: true);
    File(p.join(dir.path, 'otzaria.exe')).writeAsStringSync('1.0.0');

    final check = await managerFor(_CountingRegistry()).checkForUpdate();

    expect(check.currentState?.installDir, dir.path);
  });

  test('הרג׳יסטרי נסרק פעם אחת בכל בדיקה', () async {
    final registry = _CountingRegistry();
    final manager = managerFor(registry);

    await manager.checkForUpdate();
    expect(registry.calls, 1);
    await manager.checkForUpdate();
    expect(registry.calls, 2);
  });

  for (final hasRealApp in [false, true]) {
    test('מצב שמור של מסייע ההורדה נפסל גם בהפעלה: אוצריא קיימת=$hasRealApp',
        () async {
      final dir = Directory(p.join(root.path, 'local', 'Programs', 'Otzaria'))
        ..createSync(recursive: true);
      final assistant =
          p.join(dir.path, 'Otzaria-Download-Assistant-windows.exe');
      File(assistant).writeAsStringSync('0.30');
      final app = p.join(dir.path, 'otzaria.exe');
      if (hasRealApp) File(app).writeAsStringSync('0.9.96');
      final launcher = _RecordingLauncher();
      final manager = managerFor(_CountingRegistry(), launcher: launcher);
      await manager.adoptExistingInstall(OtzariaInstallState(
        installedTagName: '0.30',
        installDir: dir.path,
        launchPath: assistant,
        appVersion: '0.30',
      ));

      final check = await manager.checkForUpdate();

      if (hasRealApp) {
        expect(check.currentState?.launchPath, app);
        expect(check.currentState?.installedTagName, '0.9.96');
        await manager.launch();
        expect(launcher.launched, [app]);
      } else {
        expect(check.currentState, isNull);
        await expectLater(manager.launch(), throwsA(isA<StateError>()));
        expect(launcher.launched, isEmpty);
      }
    });
  }

  test('מצב שמור תקין אינו נפסל בגלל שם תיקיית האב', () async {
    final dir = Directory(p.join(root.path, 'download-assistant'))
      ..createSync();
    final app = p.join(dir.path, 'otzaria.exe');
    File(app).writeAsStringSync('0.9.96');
    final launcher = _RecordingLauncher();
    final manager = managerFor(_CountingRegistry(), launcher: launcher);
    await manager.adoptExistingInstall(OtzariaInstallState(
      installedTagName: '0.9.96',
      installDir: dir.path,
      launchPath: app,
      appVersion: '0.9.96',
    ));

    expect((await manager.checkForUpdate()).currentState?.launchPath, app);
    await manager.launch();
    expect(launcher.launched, [app]);
  });
}

class _RecordingLauncher extends OtzariaLauncher {
  final List<String> launched = [];

  @override
  Future<void> launch(String launchPath, {String? withUri}) async {
    launched.add(launchPath);
  }
}

class _CountingRegistry extends WindowsInstallRegistry {
  int calls = 0;

  @override
  Future<List<String>> otzariaInstallDirs() async {
    calls++;
    return const [];
  }
}

class _FileContentVersionReader implements InstalledVersionReader {
  const _FileContentVersionReader();

  @override
  String? readVersion(String launchPath) =>
      File(launchPath).readAsStringSync().trim();
}

class _NotRunning extends RunningOtzariaLocator {
  const _NotRunning();

  @override
  Future<RunningOtzariaProbe> probe() async =>
      (isRunning: false, launchPath: null);
}
