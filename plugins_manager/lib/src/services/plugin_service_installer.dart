import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart'
    show ElevatedProcess, aroundChildStart;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show WindowsArch;
import 'package:path/path.dart' as p;

import '../models/plugin_service.dart';

class PluginServiceInstallException implements Exception {
  const PluginServiceInstallException(this.message);
  final String message;

  @override
  String toString() => message;
}

typedef ServiceProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

typedef ServiceElevatedRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  required bool elevate,
  required bool rawLastArgument,
});

/// מריץ את מתקין השירות עם הממשק שלו, לא בשקט. ב-Windows ממתינים לסיומו;
/// ב-macOS רק פותחים את הקובץ.
class PluginServiceInstaller {
  PluginServiceInstaller({
    ServiceProcessRunner? processRunner,
    ServiceElevatedRunner? elevatedRunner,
    String? hostOs,
  })  : _run = processRunner ?? _runProcess,
        _runElevated = elevatedRunner ?? ElevatedProcess.run,
        _hostOs = hostOs ?? Platform.operatingSystem;

  final ServiceProcessRunner _run;
  final ServiceElevatedRunner _runElevated;
  final String _hostOs;

  static Future<ProcessResult> _runProcess(
      String executable, List<String> arguments) async {
    final child =
        await aroundChildStart(() => Process.start(executable, arguments));
    // Drain both pipes without retaining unbounded installer output.
    final (_, _, code) = await (
      child.stdout.drain<void>(),
      child.stderr.drain<void>(),
      child.exitCode
    ).wait;
    return ProcessResult(child.pid, code, '', '');
  }

  /// הארכיטקטורה של המחשב הזה בשמות של האתר.
  static String? hostArch() {
    if (Platform.isWindows) return WindowsArch.machine().name;
    final abi = Abi.current();
    if (abi == Abi.macosX64) return 'x64';
    if (abi == Abi.macosArm64) return 'arm64';
    return null;
  }

  /// המתקין המתאים למחשב: ארכיטקטורה זהה, אחרת "אוניברסלי", ואחרת x64
  /// (Windows ו-macOS על ARM מריצים אותו בהדמיה). `null` = אין מתאים.
  static ServiceInstallerFile? pick(
    List<ServiceInstallerFile> installers,
    String os, {
    String? arch,
  }) {
    final mine = [
      for (final file in installers)
        if (file.os == os) file,
    ];
    final host = arch ?? hostArch();
    for (final wanted in [
      host,
      'universal',
      if (host == 'arm64') 'x64',
      if (os == 'windows' && (host == 'x64' || host == 'arm64')) 'x86'
    ]) {
      for (final file in mine) {
        if (file.arch == wanted) return file;
      }
    }
    return null;
  }

  static bool supportsFile(String name, String os) {
    final ext = p.extension(name).toLowerCase();
    if (ext == '.zip') return os == 'windows' || os == 'macos';
    return os == 'windows'
        ? ext == '.exe' || ext == '.msi'
        : os == 'macos' && (ext == '.dmg' || ext == '.pkg');
  }

  Future<void> install(File installer) async {
    final t = AppL10n.strings.pluginsDomain;
    final name = p.basename(installer.path);
    if (!await installer.exists()) {
      throw PluginServiceInstallException(t.serviceInstallerMissing(name));
    }
    if (!supportsFile(name, _hostOs)) {
      throw PluginServiceInstallException(t.serviceInstallerUnsupported(name));
    }
    if (_hostOs == 'macos' || p.extension(name).toLowerCase() == '.zip') {
      final result = await _run(
        _hostOs == 'macos' ? '/usr/bin/open' : 'explorer.exe',
        [installer.path],
      );
      if (result.exitCode != 0 && _hostOs == 'macos') {
        throw PluginServiceInstallException(
          t.serviceInstallerExit(result.exitCode),
        );
      }
      return;
    }

    final isMsi = p.extension(name).toLowerCase() == '.msi';
    final executable = isMsi ? 'msiexec' : installer.path;
    final arguments = isMsi ? ['/i', installer.path] : <String>[];
    ProcessResult result;
    try {
      result = await _run(executable, arguments);
    } on ProcessException catch (e) {
      if (!ElevatedProcess.isElevationRequired(e)) {
        throw PluginServiceInstallException(
            t.serviceInstallerStartFailed('$e'));
      }
      result = await _runElevated(
        executable,
        arguments,
        elevate: true,
        rawLastArgument: false,
      );
      if (result.exitCode == ElevatedProcess.cancelledCode) {
        throw PluginServiceInstallException(t.serviceElevationDeclined);
      }
    }
    // 1602 ב-MSI הוא ביטול של המשתמש.
    if (result.exitCode != 0 && result.exitCode != 3010) {
      throw PluginServiceInstallException(
        isMsi && result.exitCode == 1602
            ? t.serviceInstallCancelled
            : t.serviceInstallerExit(result.exitCode),
      );
    }
  }
}
