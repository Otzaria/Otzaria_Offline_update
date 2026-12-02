import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// The index Otzaria reads under the drive's `mirror/` folder.
const String otzariaMirrorIndexFileName = 'otzaria-mirror-api.json';

/// `C:\…` or `C:/…` — the only mirror path Otzaria accepts.
bool isDriveLetterPath(String path) =>
    RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);

/// מה אוצריא מדווחת על עדכון ספרייה מהכונן (`library/update-from-mirror`).
/// השמות בקובץ הם ה-wire; [started], [sourceReleased] ו-[waitingForUser] אינם
/// סופיים. אחרי [sourceReleased] אוצריא לא קוראת מהכונן, עד [waitingForUser]
/// מאוחר יותר (גיבוי מהמסד המלא, מאותו כונן).
enum LibraryMirrorOutcome {
  rejected('rejected'),
  failed('failed'),
  declined('declined'),
  busy('busy'),
  started('started'),
  sourceReleased('source_released'),
  waitingForUser('waiting_for_user'),
  completed('completed'),
  completedUnverified('completed_unverified'),
  upToDate('up_to_date'),
  blocked('blocked'),
  cancelled('cancelled'),
  superseded('superseded');

  const LibraryMirrorOutcome(this.wire);

  final String wire;

  static LibraryMirrorOutcome? byWire(String wire) {
    for (final outcome in values) {
      if (outcome.wire == wire) return outcome;
    }
    return null;
  }
}

class LibraryMirrorUpdateReport {
  const LibraryMirrorUpdateReport({
    required this.request,
    required this.outcomeName,
    required this.isFinal,
    required this.at,
    this.message,
  });

  final String? request;

  /// ערך [LibraryMirrorOutcome.wire] כפי שנכתב; מילה שלא מוכרת נשמרת כמות
  /// שהיא ו-[outcome] הוא `null`.
  final String outcomeName;
  final bool isFinal;
  final DateTime at;
  final String? message;

  LibraryMirrorOutcome? get outcome => LibraryMirrorOutcome.byWire(outcomeName);

  static LibraryMirrorUpdateReport? fromJson(Object? json) {
    if (json is! Map) return null;
    final request = json['request'];
    final outcome = json['outcome'];
    final isFinal = json['final'];
    final rawAt = json['at'];
    final at = rawAt is String ? DateTime.tryParse(rawAt) : null;
    if (outcome is! String || isFinal is! bool || at == null) return null;
    if (request != null && request is! String) return null;
    final message = json['message'];
    return LibraryMirrorUpdateReport(
      request: request as String?,
      outcomeName: outcome,
      isFinal: isFinal,
      at: at.toUtc(),
      message: message is String && message.trim().isNotEmpty ? message : null,
    );
  }
}

abstract final class LibraryMirrorUpdateResults {
  static const String fileName = 'library_update_results.jsonl';

  static const Duration clockSkew = Duration(seconds: 2);

  /// שורה אחרונה שנכתבה למחצה — כולל באמצע תו — נשמטת, ולא מפילה את הקריאה.
  static Future<List<LibraryMirrorUpdateReport>> read(String dataRoot) async {
    final List<int> bytes;
    try {
      bytes = await File(p.join(dataRoot, fileName)).readAsBytes();
    } on FileSystemException {
      return const [];
    }
    final reports = <LibraryMirrorUpdateReport>[];
    for (final line in const LineSplitter().convert(
      utf8.decode(bytes, allowMalformed: true),
    )) {
      if (line.trim().isEmpty) continue;
      try {
        final report = LibraryMirrorUpdateReport.fromJson(jsonDecode(line));
        if (report != null) reports.add(report);
      } on FormatException {
        continue;
      }
    }
    return reports;
  }

  /// הדיווח האחרון של [request] מאז [since]; שורה סופית גוברת על שאינה סופית.
  /// `rejected` בלי מזהה (המזהה עצמו נפסל) אחרי [since] שייך לבקשה האחרונה.
  static LibraryMirrorUpdateReport? latestFor(
    List<LibraryMirrorUpdateReport> reports,
    String request,
    DateTime since,
  ) {
    final from = since.toUtc().subtract(clockSkew);
    LibraryMirrorUpdateReport? latest;
    for (final report in reports) {
      final ours = report.request == request ||
          (report.request == null &&
              report.outcome == LibraryMirrorOutcome.rejected);
      if (!ours || report.at.isBefore(from)) continue;
      final held = latest;
      if (held == null ||
          (report.isFinal && !held.isFinal) ||
          (report.isFinal == held.isFinal && !report.at.isBefore(held.at))) {
        latest = report;
      }
    }
    return latest;
  }
}

/// מזהה בקשה חדש, תואם `^[A-Za-z0-9_-]{1,64}$`.
String newLibraryMirrorRequestId([Random? random]) {
  final source = random ?? Random.secure();
  return base64Url.encode(
      [for (var i = 0; i < 12; i++) source.nextInt(256)]).replaceAll('=', '');
}

class LibraryMirrorUpdateTiming {
  const LibraryMirrorUpdateTiming({
    this.pollInterval = const Duration(seconds: 1),
    this.probeAfter = const Duration(seconds: 30),
    this.maxWait = const Duration(minutes: 30),
    this.probeInterval = const Duration(seconds: 10),
    this.exitGrace = const Duration(seconds: 15),
  });

  final Duration pollInterval;

  /// שתיקה (בלי שורה חדשה) שאחריה בודקים שאוצריא עוד פתוחה.
  final Duration probeAfter;

  /// תקרה להמתנה שאינה אחרי "started" או "source_released" — אחריהם אין תקרה, רק אוצריא פתוחה.
  final Duration maxWait;
  final Duration probeInterval;

  /// אוצריא שנסגרה נותנת לשורה האחרונה זמן להיקרא לפני שמוותרים.
  final Duration exitGrace;
}

enum LibraryMirrorWatchEnd {
  /// הגיעה שורה סופית.
  reported,

  /// אוצריא לא כתבה דבר — לא הצלחה: ייתכן שהחלון שלה עוד ממתין.
  silent,

  /// התחילה או ממתינה, ואז נעלמה או חרגה מהתקרה.
  stalled,

  /// המשתמש הפסיק להמתין.
  stopped,
}

class LibraryMirrorUpdateResult {
  const LibraryMirrorUpdateResult(this.end, [this.report]);

  final LibraryMirrorWatchEnd end;

  /// השורה האחרונה של הבקשה; סופית כש-[end] הוא `reported`.
  final LibraryMirrorUpdateReport? report;
}

/// מה שנמסר לאוצריא — מזהה הבקשה והרגע שממנו שורות נחשבות.
class LibraryMirrorHandoff {
  const LibraryMirrorHandoff({
    required this.requestId,
    required this.handedOffAt,
    required this.dataRoot,
  });

  final String requestId;
  final DateTime handedOffAt;
  final String dataRoot;
}

class LibraryMirrorUpdateWatcher {
  LibraryMirrorUpdateWatcher({
    required this.readReports,
    this.isOtzariaRunning,
    this.timing = const LibraryMirrorUpdateTiming(),
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
  })  : _now = now ?? DateTime.now,
        _delay = delay ?? Future<void>.delayed;

  final Future<List<LibraryMirrorUpdateReport>> Function() readReports;
  final Future<bool> Function()? isOtzariaRunning;
  final LibraryMirrorUpdateTiming timing;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _delay;

  /// מחכה לשורות של [requestId] מאז [handedOffAt]; שורה חסרה אינה הצלחה.
  /// [whileRunning] — בלי תקרה: עד שורה סופית או עד שאוצריא נסגרה.
  Future<LibraryMirrorUpdateResult> watch({
    required String requestId,
    required DateTime handedOffAt,
    void Function(LibraryMirrorUpdateReport report)? onReport,
    bool Function()? isCancelled,
    bool whileRunning = false,
  }) async {
    LibraryMirrorUpdateReport? last;
    var anchor = _now();
    DateTime? lastProbe;
    DateTime? goneSince;
    var running = true;
    while (true) {
      if (isCancelled?.call() ?? false) {
        return LibraryMirrorUpdateResult(LibraryMirrorWatchEnd.stopped, last);
      }
      final latest = LibraryMirrorUpdateResults.latestFor(
        await _read(),
        requestId,
        handedOffAt,
      );
      if (latest != null && !_sameLine(latest, last)) {
        last = latest;
        anchor = _now();
        goneSince = null;
        onReport?.call(latest);
      }
      if (latest != null && latest.isFinal) {
        return LibraryMirrorUpdateResult(
          LibraryMirrorWatchEnd.reported,
          latest,
        );
      }
      final now = _now();
      final started = last?.outcome == LibraryMirrorOutcome.started ||
          last?.outcome == LibraryMirrorOutcome.sourceReleased;
      final waited = now.difference(anchor);
      if (whileRunning || started || waited >= timing.probeAfter) {
        if (lastProbe == null ||
            now.difference(lastProbe) >= timing.probeInterval) {
          lastProbe = now;
          running = await _probe();
        }
        if (running) {
          goneSince = null;
        } else {
          goneSince ??= now;
          if (now.difference(goneSince) >= timing.exitGrace) {
            return _gaveUp(last);
          }
        }
      }
      if (!whileRunning && !started && waited >= timing.maxWait) {
        return _gaveUp(last);
      }
      await _delay(timing.pollInterval);
    }
  }

  LibraryMirrorUpdateResult _gaveUp(LibraryMirrorUpdateReport? last) =>
      LibraryMirrorUpdateResult(
        last == null
            ? LibraryMirrorWatchEnd.silent
            : LibraryMirrorWatchEnd.stalled,
        last,
      );

  static bool _sameLine(
    LibraryMirrorUpdateReport a,
    LibraryMirrorUpdateReport? b,
  ) =>
      b != null &&
      a.at == b.at &&
      a.outcomeName == b.outcomeName &&
      a.isFinal == b.isFinal;

  Future<List<LibraryMirrorUpdateReport>> _read() async {
    try {
      return await readReports();
    } on FileSystemException {
      return const [];
    }
  }

  // A probe that cannot answer must not end the wait.
  Future<bool> _probe() async {
    final probe = isOtzariaRunning;
    if (probe == null) return false;
    try {
      return await probe();
    } catch (_) {
      return true;
    }
  }
}
