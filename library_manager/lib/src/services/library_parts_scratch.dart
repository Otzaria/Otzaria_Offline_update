import 'dart:io';

import 'package:path/path.dart' as p;

/// רצפה לארכיון מפוצל אחד של עד ~2.2GB; המנוע בודק את הגודל המדויק בלי תקציב התור.
const int partsScratchMinFreeBytes = 3 * 1024 * 1024 * 1024;

/// חלקים שהושארו להמשך ולא נכתב בהם דבר כל כך הרבה זמן נמחקים.
const Duration partsScratchMaxIdle = Duration(days: 7);

/// יציבה, לא אקראית: חלק שירד חלקית ממשיך אחרי קריסה או ביטול.
Directory defaultPartsScratchRoot() => Directory(
  p.join(Directory.systemTemp.path, 'OtzariaOfflineUpdate', 'library-parts'),
);

/// תיקיית חלקי מסד מפוצל, או null (הורדה כרגיל ליעד): מראה לא נייד, תיקייה לא
/// כתיבה או נייד, או פנוי פחות מ-[minFreeBytes] אחרי [reserveBytes] (תור הכתיבה).
String? choosePartsScratchDir({
  required String mirrorDir,
  required bool Function(String path) isRemovable,
  required int? Function(String path) freeBytesFor,
  Directory? root,
  int reserveBytes = 0,
  int minFreeBytes = partsScratchMinFreeBytes,
}) {
  if (!isRemovable(mirrorDir)) return null;
  final dir = root ?? defaultPartsScratchRoot();
  try {
    dir.createSync(recursive: true);
    final probe = File(p.join(dir.path, '.write-probe-$pid'));
    try {
      probe.writeAsBytesSync(const [0]);
    } finally {
      if (probe.existsSync()) probe.deleteSync();
    }
  } on FileSystemException {
    return null;
  }
  if (isRemovable(dir.path)) return null;
  final free = freeBytesFor(dir.path);
  if (free == null || free - reserveBytes < minFreeBytes) return null;
  return dir.path;
}

/// ביטול וכשל משאירים חלקים בכוונה; גרסה חדשה או כונן אחר הופכים אותם ליתומים.
void sweepStalePartsScratch({
  Directory? root,
  DateTime? now,
  Duration maxIdle = partsScratchMaxIdle,
}) {
  try {
    final cutoff = (now ?? DateTime.now()).subtract(maxIdle);
    final base = root ?? defaultPartsScratchRoot();
    if (!base.existsSync()) return;
    for (final entry in base.listSync(followLinks: false)) {
      if (entry is! Directory) continue;
      try {
        if (_newestWrite(entry).isBefore(cutoff)) {
          entry.deleteSync(recursive: true);
        }
      } on FileSystemException {
        // Busy: the next start tries again.
      }
    }
  } on FileSystemException {
    return;
  }
}

/// הורדה פעילה מעדכנת את קובצי החלקים, לא את התיקייה.
DateTime _newestWrite(Directory dir) {
  var newest = dir.statSync().modified;
  for (final entry in dir.listSync(recursive: true, followLinks: false)) {
    final modified = entry.statSync().modified;
    if (modified.isAfter(newest)) newest = modified;
  }
  return newest;
}
