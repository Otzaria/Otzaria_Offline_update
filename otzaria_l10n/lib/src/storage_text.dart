import 'dart:io';

import 'app_l10n.dart';
import 'app_language.dart';
import 'storage_failure.dart';

/// "אין מספיק מקום" לפי שתי התבניות המתורגמות (הורדה למראה, וחיפוש חכם), בכל
/// השפות: מנוע שזרק טקסט בלבד, והשפה יכולה להתחלף אחרי הכשל.
({String needed, String free})? parseNotEnoughSpace(String error) {
  for (final language in AppLanguage.values) {
    final strings = AppL10n.stringsFor(language).libraryDomain;
    for (final template in [
      strings.mirrorNotEnoughDiskSpace,
      strings.notEnoughDiskSpace,
    ]) {
      final space = _parseTemplate(error, template);
      if (space != null) return space;
    }
  }
  return null;
}

({String needed, String free})? _parseTemplate(
  String error,
  String Function(String dir, String needed, String free) build,
) {
  const marks = ['\u0001', '\u0002', '\u0003'];
  var rest = build(marks[0], marks[1], marks[2]);
  final pattern = StringBuffer();
  final groups = <String>[];
  while (true) {
    ({String mark, int at})? next;
    for (final mark in marks) {
      final at = rest.indexOf(mark);
      if (at >= 0 && (next == null || at < next.at)) {
        next = (mark: mark, at: at);
      }
    }
    if (next == null) {
      pattern.write(RegExp.escape(rest));
      break;
    }
    pattern
      ..write(RegExp.escape(rest.substring(0, next.at)))
      ..write('(.+?)');
    groups.add(next.mark);
    rest = rest.substring(next.at + 1);
  }
  final match = RegExp(pattern.toString(), dotAll: true).firstMatch(error);
  if (match == null) return null;
  String? group(String mark) {
    final index = groups.indexOf(mark);
    return index < 0 ? null : match.group(index + 1);
  }

  final needed = group(marks[1]);
  final free = group(marks[2]);
  if (needed == null || free == null) return null;
  return (needed: needed, free: free);
}

/// ה-errno שבתוך טקסט של [FileSystemException] (`OS Error: ..., errno = 112`).
final _osErrno = RegExp(r'OS Error:[\s\S]*?errno = (\d+)');

final _pathBeforeErrno = RegExp(r"path = '(.*)' \($");
final _pathAfterErrno = RegExp(r"\), path = '(.*)'(?=\r?$)", multiLine: true);

/// הכשל האחרון מהסוג המבוקש, עם הנתיב מאותה הודעה.
({int errno, String? path})? _osErrorWhere(
  String text,
  bool Function(int errno) match,
) {
  ({int errno, String? path})? found;
  var previousEnd = 0;
  for (final m in _osErrno.allMatches(text)) {
    final errno = int.tryParse(m.group(1) ?? '');
    if (errno != null && match(errno)) {
      final path = _pathBeforeErrno
              .firstMatch(text.substring(previousEnd, m.start))
              ?.group(1) ??
          _pathAfterErrno.matchAsPrefix(text, m.end)?.group(1);
      found = (errno: errno, path: path == '' ? null : path);
    }
    previousEnd = m.end;
  }
  return found;
}

/// המתאם היחיד לכשלי אחסון ש-`seforim_library_updater` מגיש כטקסט בלבד (בלי
/// `cause`): `StateError` "אין מספיק מקום" ו-errno בתוך הודעת חריג. אחרת `null`.
StorageFullException? storageFullFromUpstream(Object? error, {bool? windows}) {
  if (error == null) return null;
  if (error is StorageFullException) return error;
  if (isStorageFull(error, windows: windows)) {
    final path = error is FileSystemException ? error.path : null;
    return StorageFullException(dir: _dirOf(path ?? ''), cause: error);
  }
  final text = error is StateError ? error.message : error.toString();
  if (parseNotEnoughSpace(text) != null) {
    return StorageFullException(message: text, cause: error);
  }
  final failure = _osErrorWhere(
    text,
    (e) => isStorageFullErrno(e, windows: windows),
  );
  if (failure != null) {
    return StorageFullException(
      dir: _dirOf(failure.path ?? ''),
      cause: error,
    );
  }
  return null;
}

String? _dirOf(String path) {
  if (path.isEmpty) return null;
  final cut = path.lastIndexOf(RegExp(r'[\\/]'));
  if (cut < 0) return null;
  return path.substring(0, cut == 0 ? 1 : cut);
}

/// המתאם לקובץ פגום שהמנוע מגיש כטקסט (`PatchDownloadException` שעוטף
/// `FileSystemException`): errno בתוך ההודעה. אחרת `null`.
StorageCorruptException? storageCorruptFromUpstream(
  Object? error, {
  bool? windows,
  bool? macos,
}) {
  if (error == null) return null;
  if (error is StorageCorruptException) return error;
  final tool = DriveCheckTool.forPlatform(windows: windows, macos: macos);
  if (isStorageCorrupt(error, windows: windows)) {
    final path = error is FileSystemException ? error.path : null;
    final os = error is FileSystemException ? error.osError : error;
    return StorageCorruptException(
      dir: _dirOf(path ?? ''),
      path: path == '' ? null : path,
      cause: error,
      errno: os is OSError ? os.errorCode : null,
      tool: tool,
    );
  }
  final text = error is StateError ? error.message : error.toString();
  final failure = _osErrorWhere(
    text,
    (e) => isStorageCorruptErrno(e, windows: windows),
  );
  if (failure != null) {
    return StorageCorruptException(
      dir: _dirOf(failure.path ?? ''),
      path: failure.path,
      cause: error,
      errno: failure.errno,
      tool: tool,
    );
  }
  return null;
}
