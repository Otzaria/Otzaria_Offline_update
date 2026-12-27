import 'dart:io';

import 'package:error_reports_manager/error_reports_manager.dart'
    show parseLauncherLog;
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/services/app_paths.dart';

void main() {
  final log = File('windows/runner/startup_log.cpp').readAsStringSync();

  test('the Windows runner records an engine failure before exiting', () {
    final source = File('windows/runner/main.cpp').readAsStringSync();
    final failure = source.indexOf('if (!window.Create(');
    final record = source.indexOf('startup_log::RecordEngineFailure()');
    final exit = source.indexOf('return EXIT_FAILURE;', failure);

    expect(failure, isNonNegative);
    expect(record, inExclusiveRange(failure, exit));
    expect(
      File('windows/runner/CMakeLists.txt').readAsStringSync(),
      contains('"startup_log.cpp"'),
    );
  });

  test('the engine-less window is gone before the box pumps messages', () {
    final source = File('windows/runner/main.cpp').readAsStringSync();
    final destroy = source.indexOf('window.Destroy();');

    expect(destroy, isNonNegative);
    expect(source.indexOf('MessageBoxW('), greaterThan(destroy));
  });

  test('it writes to the same folders as the launcher log', () {
    expect(log, contains('L"${AppPaths.dirName}"'));
    expect(log, contains('L"${AppPaths.machineDirName}"'));
    expect(log, contains(r'L"\\logs"'));
    expect(AppPaths.logsDirName, 'logs');
    expect(log, contains(r'L"\\launcher.log"'));
  });

  test('its line reads as an error in the launcher log', () {
    expect(log, contains('"%04u-%02u-%02uT%02u:%02u:%02u.%03u"'));
    expect(log, contains('" [ERROR] Startup failure:'));

    final blocks = parseLauncherLog(
      '2026-01-02T03:04:05.006 [ERROR] Startup failure: x\n',
    );
    expect(blocks.single.level, 'ERROR');
    expect(blocks.single.timestamp, DateTime(2026, 1, 2, 3, 4, 5, 6));
  });
}
