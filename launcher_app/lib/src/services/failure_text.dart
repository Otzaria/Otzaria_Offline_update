import 'dart:async';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart'
    show GithubRateLimitException;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaUserError;

import 'elevation.dart';
import 'storage_failure.dart';

/// משפט למשתמש על [error] — או `null` כשאין סיבה מוכרת. כללים בלבד, בלי
/// מודל ובלי טעינה: רץ רק ברגע כשל.
String? knownFailureText(Object error, {bool? windows}) {
  if (_knownSingle(error, windows) case final text?) return text;
  for (final cause in _unwrap(error)) {
    if (_knownSingle(cause, windows) case final text?) return text;
  }
  return null;
}

// הורדות רצות במקביל, והחריג האמיתי מגיע עטוף ב-ParallelWaitError או AsyncError.
Iterable<Object> _unwrap(Object error, [int depth = 0]) sync* {
  if (depth > 8) return;
  final List<Object?> children = switch (error) {
    AsyncError(:final error) => [error],
    ParallelWaitError(:final errors) =>
      errors is Iterable ? errors.cast<Object?>().toList() : [errors],
    _ => const <Object?>[],
  };
  for (final child in children) {
    final inner = child is AsyncError ? child.error : child;
    if (inner == null) continue;
    yield inner;
    yield* _unwrap(inner, depth + 1);
  }
}

String? _knownSingle(Object error, bool? windows) {
  final c = AppL10n.strings.common;
  final isWindows = windows ?? Platform.isWindows;
  if (error is GithubRateLimitException) return error.message;
  if (findStorageFull(error, windows: windows) case final full?) {
    return full.toString();
  }
  if (findStorageCorrupt(error, windows: windows) case final damaged?) {
    return damaged.toString();
  }
  if (error is FileSystemException) {
    final path = error.path ?? '';
    final code = error.osError?.errorCode;
    if (code != null && path.isNotEmpty) {
      final kind = _fileKind(code, isWindows);
      if (kind != null) {
        return switch (kind) {
          _FileKind.inUse => c.failureFileInUse(path),
          _FileKind.writeProtected => c.failureWriteProtected(path),
          _FileKind.pathTooLong => c.failurePathTooLong(path),
          _FileKind.driveGone => c.failureDriveGone(path),
          _FileKind.missing => c.failureFileMissing(path),
        };
      }
    }
  }
  if (error is SocketException || error is TimeoutException) {
    return c.failureNetwork;
  }
  return null;
}

/// הטקסט שמוצג למשתמש: הסיבה המוכרת, ובהיעדרה הטקסט של החריג (עם עצת
/// ההרשאות כשזו שגיאת הרשאות).
String describeFailure(Object error, {bool? windows}) {
  final known = knownFailureText(error, windows: windows);
  if (known != null) return known;
  final leaves = _unwrap(error).where((e) => e is! ParallelWaitError).toList();
  final target = leaves.firstWhere(
    (e) => Elevation.isAccessDenied(e, isWindows: windows),
    orElse: () => leaves.firstOrNull ?? error,
  );
  final described = Elevation.describe(target, isWindows: windows);
  // חריג גולמי של המערכת אינו משפט למשתמש; חריג של התוכנה כבר מתורגם.
  if (!_isRaw(target) || described != target.toString()) return described;
  return AppL10n.strings.common.failureUnknown(_detail(target));
}

bool _isRaw(Object error) =>
    error is! OtzariaUserError &&
    (error is Error ||
        error is FormatException ||
        error is IOException ||
        error is ProcessException ||
        error is OSError);

String _detail(Object error) {
  final text = '${error.runtimeType}: $error'.replaceAll(RegExp(r'\s+'), ' ');
  return text.length <= 300 ? text : '${text.substring(0, 300)}…';
}

enum _FileKind { inUse, writeProtected, pathTooLong, driveGone, missing }

// 32/33 שיתוף, 19 הגנת כתיבה, 206 נתיב, 21/55/1117 כונן, 2/3 חסר. ב-POSIX:
// 16/26 תפוס, 30 EROFS, 36/63 שם ארוך, 19/6/5 כונן, 2 ENOENT.
_FileKind? _fileKind(int code, bool windows) {
  if (windows) {
    return switch (code) {
      32 || 33 => _FileKind.inUse,
      19 => _FileKind.writeProtected,
      206 => _FileKind.pathTooLong,
      21 || 55 || 1117 => _FileKind.driveGone,
      2 || 3 => _FileKind.missing,
      _ => null,
    };
  }
  return switch (code) {
    16 || 26 => _FileKind.inUse,
    30 => _FileKind.writeProtected,
    36 || 63 => _FileKind.pathTooLong,
    19 || 6 || 5 => _FileKind.driveGone,
    2 => _FileKind.missing,
    _ => null,
  };
}
