import 'dart:convert';
import 'dart:io';

import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sandbox.dart';

final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

String _line(
  String? request,
  String outcome, {
  required bool final_,
  required DateTime at,
  String? message,
}) =>
    jsonEncode({
      'request': request,
      'outcome': outcome,
      'final': final_,
      'message': message,
      'at': at.toUtc().toIso8601String(),
    });

void main() {
  sandboxRealDataRoot();

  late Directory root;
  final t0 = DateTime.utc(2026, 11, 29, 10);

  setUp(() => root = Directory.systemTemp.createTempSync('mirror-update-'));
  tearDown(() => root.deleteSync(recursive: true));

  File results() =>
      File(p.join(root.path, LibraryMirrorUpdateResults.fileName));

  group('הקישור והמזהה', () {
    test('הקישור נושא נתיב מקודד ואת מזהה הבקשה', () {
      final link = OtzariaDeepLinks.libraryUpdateFromMirror(
        mirrorPath: r'D:\כונן אוצריא\OtzariaData\mirror',
        requestId: 'abc_-1',
      );
      final uri = Uri.parse(link);

      expect(uri.scheme, 'otzaria');
      expect(uri.host, 'library');
      expect(uri.path, '/update-from-mirror');
      expect(uri.queryParameters['path'], r'D:\כונן אוצריא\OtzariaData\mirror');
      expect(uri.queryParameters['request'], 'abc_-1');
    });

    test('אוצריא מקבלת רק נתיב עם אות כונן', () {
      expect(isDriveLetterPath(r'D:\OtzariaData\mirror'), isTrue);
      expect(isDriveLetterPath('e:/OtzariaData/mirror'), isTrue);
      expect(isDriveLetterPath(r'\\server\share\OtzariaData\mirror'), isFalse);
      expect(isDriveLetterPath('/Volumes/USB/OtzariaData/mirror'), isFalse);
      expect(isDriveLetterPath('D:mirror'), isFalse);
    });

    test('כל מזהה חדש תואם את התבנית וייחודי', () {
      final ids = {for (var i = 0; i < 200; i++) newLibraryMirrorRequestId()};

      expect(ids, hasLength(200));
      expect(ids.every(_idPattern.hasMatch), isTrue);
    });
  });

  group('יכולת', () {
    test('libraryUpdateFromMirror נקרא כמספר שלם בלבד', () {
      expect(
        OtzariaCapabilities.fromJson({'libraryUpdateFromMirror': 1})
            ?.libraryUpdateFromMirror,
        1,
      );
      expect(
        OtzariaCapabilities.fromJson({'libraryUpdateFromMirror': '1'})
            ?.libraryUpdateFromMirror,
        isNull,
      );
      expect(
        OtzariaCapabilities.fromJson({})?.libraryUpdateFromMirror,
        isNull,
      );
    });
  });

  group('קריאת התוצאות', () {
    test('אין קובץ — אין דיווחים', () async {
      expect(await LibraryMirrorUpdateResults.read(root.path), isEmpty);
    });

    test('שורה שנכתבה למחצה, גם באמצע תו, נשמטת ושאר השורות נקראות', () async {
      final good = _line('r1', 'started', final_: false, at: t0);
      final half = utf8.encode(
        _line('r1', 'completed',
            final_: true, at: t0, message: 'הספרייה עודכנה'),
      );
      // חותך בתוך התו העברי האחרון של ההודעה.
      final cut = half.sublist(0, half.length - 14);
      results().writeAsBytesSync([
        ...utf8.encode('$good\n'),
        ...utf8.encode('{broken\n\n'),
        ...cut,
      ]);

      final reports = await LibraryMirrorUpdateResults.read(root.path);

      expect(reports.map((r) => r.outcomeName), ['started']);
    });

    test('שורה בלי שדות חובה, או עם final שאינו בוליאני, נשמטת', () async {
      results().writeAsStringSync([
        '{"request":"r1","outcome":"started","at":"${t0.toIso8601String()}"}',
        '{"request":"r1","outcome":"started","final":"no","at":"x"}',
        '{"request":5,"outcome":"started","final":false,"at":"${t0.toIso8601String()}"}',
        _line(null, 'rejected', final_: true, at: t0),
      ].join('\n'));

      final reports = await LibraryMirrorUpdateResults.read(root.path);

      expect(reports, hasLength(1));
      expect(reports.single.request, isNull);
      expect(reports.single.outcome, LibraryMirrorOutcome.rejected);
    });

    test('מילה שלא מוכרת נשמרת, בלי outcome', () async {
      results().writeAsStringSync(
        _line('r1', 'brand_new', final_: true, at: t0),
      );

      final report = (await LibraryMirrorUpdateResults.read(root.path)).single;

      expect(report.outcome, isNull);
      expect(report.outcomeName, 'brand_new');
      expect(report.isFinal, isTrue);
    });

    test('כל אחד מהמילים של אוצריא מוכר', () {
      for (final name in [
        'rejected',
        'failed',
        'declined',
        'busy',
        'started',
        'source_released',
        'waiting_for_user',
        'completed',
        'completed_unverified',
        'up_to_date',
        'blocked',
        'cancelled',
        'superseded',
      ]) {
        expect(LibraryMirrorOutcome.byWire(name)?.wire, name);
      }
    });
  });

  group('התאמת שורות', () {
    List<LibraryMirrorUpdateReport> parse(List<String> lines) => [
          for (final line in lines)
            LibraryMirrorUpdateReport.fromJson(jsonDecode(line))!,
        ];

    test('רק הבקשה הזו, ורק מאז המסירה (עם סטייה של שעון)', () {
      final reports = parse([
        _line('other', 'completed', final_: true, at: t0),
        _line('mine', 'completed',
            final_: true, at: t0.subtract(const Duration(minutes: 1))),
        _line(null, 'busy', final_: true, at: t0),
        _line('mine', 'started',
            final_: false, at: t0.subtract(const Duration(seconds: 1))),
      ]);

      final latest = LibraryMirrorUpdateResults.latestFor(reports, 'mine', t0);

      expect(latest?.outcomeName, 'started');
      expect(
        LibraryMirrorUpdateResults.latestFor(reports, 'nobody', t0),
        isNull,
      );
    });

    test('rejected בלי מזהה אחרי המסירה שייך לבקשה האחרונה', () {
      final reports = parse([
        _line(null, 'rejected',
            final_: true, at: t0.subtract(const Duration(minutes: 1))),
        _line('mine', 'waiting_for_user', final_: false, at: t0),
      ]);
      expect(
        LibraryMirrorUpdateResults.latestFor(reports, 'mine', t0)?.outcomeName,
        'waiting_for_user',
      );

      final after = parse([
        _line('mine', 'waiting_for_user', final_: false, at: t0),
        _line(null, 'rejected',
            final_: true, at: t0.add(const Duration(seconds: 1))),
        _line(null, 'busy',
            final_: true, at: t0.add(const Duration(seconds: 2))),
      ]);
      expect(
        LibraryMirrorUpdateResults.latestFor(after, 'mine', t0)?.outcomeName,
        'rejected',
      );
    });

    test('שורה סופית גוברת, ובין שוות האחרונה', () {
      final reports = parse([
        _line('mine', 'started', final_: false, at: t0),
        _line('mine', 'waiting_for_user',
            final_: false, at: t0.add(const Duration(seconds: 5))),
        _line('mine', 'cancelled',
            final_: true, at: t0.add(const Duration(seconds: 3))),
      ]);

      expect(
        LibraryMirrorUpdateResults.latestFor(reports, 'mine', t0)?.outcomeName,
        'cancelled',
      );
    });

    test('source_released באותה שנייה אחרי started — האחרון בקובץ גובר', () {
      final reports = parse([
        _line('mine', 'started', final_: false, at: t0),
        _line('mine', 'source_released', final_: false, at: t0),
      ]);

      expect(
        LibraryMirrorUpdateResults.latestFor(reports, 'mine', t0)?.outcomeName,
        'source_released',
      );
    });
  });

  group('ההמתנה', () {
    // שעון מדומה: כל "המתנה" מקדמת אותו, ואין זמן אמיתי.
    late DateTime clock;
    late List<LibraryMirrorUpdateReport> reports;
    late bool running;
    late int probes;
    late List<(Duration, void Function())> script;

    void at(Duration offset, void Function() act) => script.add((offset, act));

    LibraryMirrorUpdateWatcher watcher({
      LibraryMirrorUpdateTiming timing = const LibraryMirrorUpdateTiming(),
      bool withProbe = true,
    }) =>
        LibraryMirrorUpdateWatcher(
          readReports: () async => List.of(reports),
          isOtzariaRunning: withProbe
              ? () async {
                  probes++;
                  return running;
                }
              : null,
          timing: timing,
          now: () => clock,
          delay: (d) async {
            clock = clock.add(d);
            for (final (offset, act) in List.of(script)) {
              if (!clock.isBefore(t0.add(offset))) {
                script.remove(script.firstWhere((e) => e.$1 == offset));
                act();
              }
            }
          },
        );

    void report(String outcome, {bool final_ = false, String? message}) =>
        reports.add(LibraryMirrorUpdateReport(
          request: 'mine',
          outcomeName: outcome,
          isFinal: final_,
          at: clock,
          message: message,
        ));

    setUp(() {
      clock = t0;
      reports = [];
      running = true;
      probes = 0;
      script = [];
    });

    Future<LibraryMirrorUpdateResult> run(
      LibraryMirrorUpdateWatcher w, {
      List<String>? seen,
      bool Function()? isCancelled,
      bool whileRunning = false,
    }) =>
        w.watch(
          requestId: 'mine',
          handedOffAt: t0,
          onReport: (r) => seen?.add(r.outcomeName),
          isCancelled: isCancelled,
          whileRunning: whileRunning,
        );

    test('שתיקה ארוכה לפני started אינה מסתיימת, ואז started ו-completed',
        () async {
      final seen = <String>[];
      at(const Duration(minutes: 3), () => report('started'));
      at(const Duration(minutes: 40),
          () => report('completed', final_: true, message: 'סיימתי'));

      final result = await run(watcher(), seen: seen);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, LibraryMirrorOutcome.completed);
      expect(result.report?.message, 'סיימתי');
      expect(seen, ['started', 'completed']);
      // אחרי started אין תקרה: 37 דקות של התקדמות שקטה לא הפילו את ההמתנה.
      expect(clock.difference(t0), greaterThan(const Duration(minutes: 39)));
    });

    for (final outcome in ['rejected', 'failed', 'declined', 'busy']) {
      test('$outcome סופי נמסר מיד', () async {
        report(outcome, final_: true);

        final result = await run(watcher());

        expect(result.end, LibraryMirrorWatchEnd.reported);
        expect(result.report?.outcomeName, outcome);
        expect(probes, 0);
      });
    }

    test('שורות של בקשה אחרת או ישנות מההמסירה אינן נספרות', () async {
      reports.add(LibraryMirrorUpdateReport(
        request: 'other',
        outcomeName: 'completed',
        isFinal: true,
        at: t0,
      ));
      reports.add(LibraryMirrorUpdateReport(
        request: 'mine',
        outcomeName: 'completed',
        isFinal: true,
        at: t0.subtract(const Duration(hours: 1)),
      ));
      running = false;

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.silent);
      expect(result.report, isNull);
    });

    test('אין שורה, אוצריא פתוחה: ממשיכים עד התקרה', () async {
      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.silent);
      expect(clock.difference(t0), const Duration(minutes: 30));
      expect(probes, greaterThan(0));
    });

    test('אין שורה, אוצריא סגורה: מוותרים אחרי כחצי דקה וחסד, לא לפני',
        () async {
      running = false;

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.silent);
      expect(probes, greaterThan(0));
      expect(clock.difference(t0),
          greaterThanOrEqualTo(const Duration(seconds: 45)));
      expect(clock.difference(t0), lessThan(const Duration(minutes: 1)));
    });

    test('בחצי הדקה הראשונה אוצריא עוד לא נבדקת — היא רק נפתחת', () async {
      running = false;
      at(const Duration(seconds: 20), () => report('completed', final_: true));

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(probes, 0);
    });

    test('started ואוצריא נסגרת בלי שורה סופית: stalled, אחרי מעט חסד',
        () async {
      at(const Duration(seconds: 30), () => report('started'));
      at(const Duration(minutes: 2), () => running = false);

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.stalled);
      expect(result.report?.outcome, LibraryMirrorOutcome.started);
    });

    test('השורה הסופית שנכתבה ממש לפני הסגירה נקראת בתוך החסד', () async {
      at(const Duration(seconds: 30), () => report('started'));
      at(const Duration(minutes: 2), () {
        running = false;
        report('completed', final_: true);
      });

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, LibraryMirrorOutcome.completed);
    });

    test('waiting_for_user מאפס את התקרה ונשאר תחתיה', () async {
      at(const Duration(minutes: 4), () => report('waiting_for_user'));

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.stalled);
      expect(result.report?.outcome, LibraryMirrorOutcome.waitingForUser);
      expect(
        clock.difference(t0),
        const Duration(minutes: 4) + const Duration(minutes: 30),
      );
    });

    test('בלי בדיקת "פתוחה?" אין המתנה אחרי חצי הדקה', () async {
      final result = await run(watcher(withProbe: false));

      expect(result.end, LibraryMirrorWatchEnd.silent);
      expect(clock.difference(t0), lessThan(const Duration(minutes: 1)));
    });

    test('whileRunning: בלי תקרה כל עוד אוצריא פתוחה', () async {
      at(const Duration(minutes: 50), () => report('completed', final_: true));

      final result = await run(watcher(), whileRunning: true);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, LibraryMirrorOutcome.completed);
    });

    test('whileRunning: אוצריא סגורה נבדקת מיד, ונגמר אחרי החסד', () async {
      running = false;

      final result = await run(watcher(), whileRunning: true);

      expect(result.end, LibraryMirrorWatchEnd.silent);
      expect(clock.difference(t0), lessThan(const Duration(seconds: 20)));
    });

    test('הפסקת המתנה על ידי המשתמש', () async {
      at(const Duration(seconds: 10), () => report('started'));
      var stop = false;
      at(const Duration(seconds: 20), () => stop = true);

      final result = await run(watcher(), isCancelled: () => stop);

      expect(result.end, LibraryMirrorWatchEnd.stopped);
      expect(result.report?.outcome, LibraryMirrorOutcome.started);
    });

    test('שורה סופית של מילה לא מוכרת נמסרת — ההחלטה למי שקורא', () async {
      report('from_the_future', final_: true);

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, isNull);
    });

    test('source_released אינו סופי: ההמתנה נמשכת עד השורה הסופית', () async {
      final seen = <String>[];
      at(const Duration(seconds: 10), () => report('started'));
      at(const Duration(minutes: 3), () => report('source_released'));
      at(const Duration(minutes: 45), () => report('completed', final_: true));

      final result = await run(watcher(), seen: seen);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(result.report?.outcome, LibraryMirrorOutcome.completed);
      expect(seen, ['started', 'source_released', 'completed']);
      // אחרי השחרור אין תקרה: 42 דקות של החלה שקטה לא הפילו את ההמתנה.
      expect(clock.difference(t0), greaterThan(const Duration(minutes: 44)));
    });

    test('source_released בלי started קודם נמסר, ואחריו אין תקרה', () async {
      final seen = <String>[];
      at(const Duration(minutes: 2), () => report('source_released'));
      at(const Duration(minutes: 50), () => report('completed', final_: true));

      final result = await run(watcher(), seen: seen);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(seen, ['source_released', 'completed']);
    });

    test('waiting_for_user אחרי השחרור נמסר אחריו — הכונן שוב נחוץ', () async {
      final seen = <String>[];
      at(const Duration(seconds: 10), () => report('started'));
      at(const Duration(minutes: 1), () => report('source_released'));
      at(const Duration(minutes: 2), () => report('waiting_for_user'));
      at(const Duration(minutes: 3), () => report('source_released'));
      at(const Duration(minutes: 4), () => report('completed', final_: true));

      final result = await run(watcher(), seen: seen);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(seen, [
        'started',
        'source_released',
        'waiting_for_user',
        'source_released',
        'completed',
      ]);
    });

    test('source_released ואוצריא נסגרת בלי שורה סופית: stalled', () async {
      at(const Duration(seconds: 30), () => report('source_released'));
      at(const Duration(minutes: 2), () => running = false);

      final result = await run(watcher());

      expect(result.end, LibraryMirrorWatchEnd.stalled);
      expect(result.report?.outcome, LibraryMirrorOutcome.sourceReleased);
    });

    test('מילה לא מוכרת שאינה סופית נמסרת ואינה מסיימת את ההמתנה', () async {
      final seen = <String>[];
      at(const Duration(seconds: 10), () => report('from_the_future'));
      at(const Duration(minutes: 1), () => report('completed', final_: true));

      final result = await run(watcher(), seen: seen);

      expect(result.end, LibraryMirrorWatchEnd.reported);
      expect(seen, ['from_the_future', 'completed']);
    });

    test('בדיקת "פתוחה?" שזורקת אינה מסיימת את ההמתנה', () async {
      final w = LibraryMirrorUpdateWatcher(
        readReports: () async => List.of(reports),
        isOtzariaRunning: () async => throw StateError('probe'),
        now: () => clock,
        delay: (d) async {
          clock = clock.add(d);
          if (clock.difference(t0) > const Duration(minutes: 20) &&
              reports.isEmpty) {
            report('completed', final_: true);
          }
        },
      );

      final result = await run(w);

      expect(result.end, LibraryMirrorWatchEnd.reported);
    });
  });
}
