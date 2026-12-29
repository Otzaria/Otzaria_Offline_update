import 'dart:io';

import 'package:error_reports_manager/error_reports_manager.dart'
    show LauncherLogFormat, parseLauncherLog;
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/screens/startup_failure_screen.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/services/app_paths.dart';
import 'package:launcher_app/src/services/startup_failure.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart';
import 'package:path/path.dart' as p;

import 'test_harness.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('startup_failure_');
    AppLogger.resetForTest();
  });

  tearDown(() async {
    await AppLogger.maybeInstance?.flush();
    AppLogger.resetForTest();
    temp.deleteSync(recursive: true);
  });

  String logText(String path) => File(path).readAsStringSync();

  test('errors from before the logger reach the log once it opens', () async {
    final errors = StartupErrors()
      ..report(
        LauncherLogFormat.platformError,
        StateError('early'),
        StackTrace.current,
      );

    final log = await AppLogger.init(temp.path);
    errors
      ..flushTo(log)
      ..flushTo(log);
    await log.flush();

    expect('Bad state: early'.allMatches(logText(log.filePath)).length, 1);
  });

  test('the first errors are the ones kept', () async {
    final errors = StartupErrors();
    for (var i = 0; i < StartupErrors.maxPending + 5; i++) {
      errors.report('context', 'error-$i', null);
    }

    final log = await AppLogger.init(temp.path);
    errors.flushTo(log);
    await log.flush();

    final text = logText(log.filePath);
    expect(text, contains('error-0\n'));
    expect(text, contains('error-${StartupErrors.maxPending - 1}\n'));
    expect(text, isNot(contains('error-${StartupErrors.maxPending}\n')));
  });

  test('a failure before the logger is written next to the program', () async {
    final errors = StartupErrors()..report('before', 'first cause', null);

    final path = await errors.recordFailure(
      const FileSystemException('boom'),
      StackTrace.current,
      version: '9.9.9',
      logRoots: [temp.path],
    );

    expect(path, p.join(temp.path, 'logs', 'launcher.log'));
    expect(logText(path!), contains('first cause'));
    final blocks = parseLauncherLog(logText(path));
    expect(blocks.any((b) => b.isFatalError), isTrue);
  });

  test('an open logger keeps its file', () async {
    final log = await AppLogger.init(temp.path);

    final path = await StartupErrors().recordFailure(
      StateError('late'),
      StackTrace.current,
      version: '9.9.9',
      logRoots: [p.join(temp.path, 'other')],
    );

    expect(path, log.filePath);
    expect(logText(path!), contains('Bad state: late'));
  });

  test('a logger that cannot write uses the machine folder', () async {
    final log = await AppLogger.init(temp.path);
    await log.flush();
    File(log.filePath).deleteSync();
    Directory(log.filePath).createSync();
    final fallback = p.join(temp.path, 'machine');

    final path = await StartupErrors().recordFailure(
      StateError('failed to start'),
      StackTrace.current,
      version: '9.9.9',
      logRoots: [temp.path, fallback],
    );

    expect(path, p.join(fallback, 'logs', 'launcher.log'));
    expect(logText(path!), contains('Bad state: failed to start'));
  });

  test('a root that cannot be written falls back to the next one', () async {
    // קובץ במקום תיקייה — כמו כונן שאי אפשר ליצור בו כלום.
    final blocked = File(p.join(temp.path, 'blocked'))..writeAsStringSync('');
    final fallback = p.join(temp.path, 'machine');

    final root = await StartupErrors.firstWritableRoot([
      blocked.path,
      fallback,
    ]);

    expect(root, fallback);
  });

  test('the drive comes before this computer', () {
    final roots = StartupErrors.startupLogRoots(
      resolvedExecutable: p.join(temp.path, 'app-files', 'launcher_app.exe'),
      environment: {'LOCALAPPDATA': p.join(temp.path, 'local')},
      isWindows: true,
      isMacOS: false,
    );

    expect(roots, [
      p.join(temp.path, 'app-files', AppPaths.dirName),
      p.join(temp.path, 'local', AppPaths.machineDirName),
    ]);
  });

  testWidgets('the failure screen shows the error and where the log is', (
    tester,
  ) async {
    final t = stringsOf().startupFailure;
    var closed = false;

    await pumpScreen(
      tester,
      StartupFailureScreen(
        error: 'boom',
        logPath: r'E:\app-files\OtzariaData\logs\launcher.log',
        showWindowButtons: false,
        onClose: () => closed = true,
      ),
    );

    expect(find.text(t.title), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
    expect(find.text(t.logFileTitle), findsOneWidget);
    expect(find.byType(ActionButton), findsNWidgets(2));

    await tester.tap(find.widgetWithText(ActionButton, t.closeButton));
    expect(closed, isTrue);
  });

  testWidgets('without a log file there is no path to copy', (tester) async {
    await pumpScreen(
      tester,
      const StartupFailureScreen(
        error: 'boom',
        logPath: null,
        showWindowButtons: false,
      ),
    );

    expect(find.text(stringsOf().startupFailure.logFileTitle), findsNothing);
    expect(find.byType(ActionButton), findsOneWidget);
  });
}
