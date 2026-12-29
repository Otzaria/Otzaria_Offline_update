import 'dart:io';

import 'package:error_reports_manager/error_reports_manager.dart'
    show LauncherLogFormat;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'app_paths.dart';

/// שגיאות העלייה: מה שקרה לפני שיש לוג נשמר בזיכרון ונכתב כשהוא נפתח.
class StartupErrors {
  static const int maxPending = 20;

  final List<(String, Object, StackTrace?)> _pending = [];

  void report(String context, Object error, StackTrace? stackTrace) {
    final log = AppLogger.maybeInstance;
    if (log != null) {
      log.error(context, error, stackTrace);
      return;
    }
    debugPrint('$context (לפני אתחול הלוג): $error\n$stackTrace');
    // הראשונות נשמרות: הן הסיבה, ומה שאחריהן תוצאה.
    if (_pending.length < maxPending) {
      _pending.add((context, error, stackTrace));
    }
  }

  void flushTo(AppLogger log) {
    for (final (context, error, stackTrace) in _pending) {
      log.error(context, error, stackTrace);
    }
    _pending.clear();
  }

  /// רושם כשל שעצר את העלייה, ומחזיר את קובץ הלוג שאליו נכתב.
  Future<String?> recordFailure(
    Object error,
    StackTrace stackTrace, {
    required String version,
    List<String>? logRoots,
  }) async {
    try {
      Future<bool> writeTo(AppLogger log) async {
        flushTo(log);
        log.error(
          LauncherLogFormat.uncaughtMessage(LauncherLogFormat.zoneError, error),
          error,
          stackTrace,
        );
        return log.flush().then((_) => !log.hasUnwrittenLines).timeout(
              const Duration(seconds: 3),
              onTimeout: () => false,
            );
      }

      final current = AppLogger.maybeInstance;
      if (current != null && await writeTo(current)) return current.filePath;

      final roots = logRoots ?? startupLogRoots();
      final root = await firstWritableRoot([
        for (final root in roots)
          if (!p.equals(
              p.join(root, AppPaths.logsDirName), current?.logDir ?? ''))
            root,
      ]);
      final fallback = await AppLogger.init(root, version: version);
      return await writeTo(fallback) ? fallback.filePath : null;
    } catch (e) {
      debugPrint('רישום כשל העלייה נכשל: $e');
      return null;
    }
  }

  /// הכונן קודם, ואחריו המחשב — אותן תיקיות כמו [AppPaths].
  static List<String> startupLogRoots({
    String? resolvedExecutable,
    Map<String, String>? environment,
    bool? isWindows,
    bool? isMacOS,
  }) {
    final macOS = isMacOS ?? Platform.isMacOS;
    final machine = AppPaths.machineStateDir(
      environment ?? Platform.environment,
      isWindows: isWindows ?? Platform.isWindows,
      isMacOS: macOS,
    );
    return [
      p.join(
        AppPaths.executableRoot(
          resolvedExecutable ?? Platform.resolvedExecutable,
          isMacOS: macOS,
        ),
        AppPaths.dirName,
      ),
      if (machine != null) machine,
    ];
  }

  /// `AppLogger` בולע כשלי כתיבה; פתיחה בלבד מצליחה גם בכונן מלא.
  static Future<String> firstWritableRoot(List<String> roots) async {
    for (final root in roots) {
      try {
        final dir = Directory(p.join(root, AppPaths.logsDirName));
        await dir.create(recursive: true);
        final file = File(p.join(dir.path, 'launcher.log'));
        await file.writeAsString('\n', mode: FileMode.append, flush: true);
        return root;
      } on FileSystemException {
        continue;
      }
    }
    return Directory.systemTemp.path;
  }
}
