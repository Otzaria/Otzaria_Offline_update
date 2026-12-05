import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/download_plan.dart';
import 'package:launcher_app/src/services/failure_text.dart';
import 'package:launcher_app/src/shell/download_failure.dart';
import 'package:launcher_app/src/shell/shell_tasks.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart'
    show GithubRateLimitException;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaUserError;

FileSystemException _fs(int code) =>
    FileSystemException('x', r'D:\Otzaria\a.db', OSError('x', code));

void main() {
  AppL10n.use(AppLanguage.hebrew);
  setUp(() => AppL10n.use(AppLanguage.hebrew));

  final c = AppL10n.strings.common;

  group('describeFailure — Windows', () {
    test('קובץ בשימוש', () {
      expect(
        describeFailure(_fs(32), windows: true),
        c.failureFileInUse(r'D:\Otzaria\a.db'),
      );
    });

    test('כונן מוגן כתיבה', () {
      expect(
        describeFailure(_fs(19), windows: true),
        c.failureWriteProtected(r'D:\Otzaria\a.db'),
      );
    });

    test('נתיב ארוך מדי', () {
      expect(
        describeFailure(_fs(206), windows: true),
        c.failurePathTooLong(r'D:\Otzaria\a.db'),
      );
    });

    test('כונן שנותק', () {
      expect(
        describeFailure(_fs(1117), windows: true),
        c.failureDriveGone(r'D:\Otzaria\a.db'),
      );
    });

    test('קובץ שנעלם', () {
      expect(
        describeFailure(_fs(2), windows: true),
        c.failureFileMissing(r'D:\Otzaria\a.db'),
      );
    });
  });

  group('describeFailure — POSIX ועטיפות', () {
    test('record של futures שומר את סיבת הכשל', () async {
      try {
        await (Future<void>.error(_fs(32)), Future<void>.value()).wait;
        fail('expected a parallel error');
      } catch (error) {
        expect(
          describeFailure(error, windows: true),
          c.failureFileInUse(r'D:\Otzaria\a.db'),
        );
      }
    });

    test('AsyncError מקונן אינו מסתיר את סוג החריג הפנימי', () {
      final error = AsyncError(
        AsyncError(
          AsyncError(StateError('deep'), StackTrace.empty),
          StackTrace.empty,
        ),
        StackTrace.empty,
      );
      expect(
        describeFailure(error),
        c.failureUnknown('StateError: Bad state: deep'),
      );
    });

    test('קוד EINPROGRESS של macOS אינו נתיב ארוך', () {
      expect(
        knownFailureText(_fs(36), windows: false, macos: true),
        isNull,
      );
      expect(
        knownFailureText(_fs(63), windows: false, macos: true),
        c.failurePathTooLong(r'D:\Otzaria\a.db'),
      );
      expect(
        knownFailureText(_fs(36), windows: false, macos: false),
        c.failurePathTooLong(r'D:\Otzaria\a.db'),
      );
      expect(
        knownFailureText(_fs(63), windows: false, macos: false),
        isNull,
      );
    });

    test('קובץ תפוס ב-POSIX', () {
      expect(
        describeFailure(_fs(26), windows: false),
        c.failureFileInUse(r'D:\Otzaria\a.db'),
      );
    });

    test('קוד 123 של Windows אינו נתיב ארוך', () {
      expect(
        describeFailure(_fs(123), windows: true),
        isNot(c.failurePathTooLong(r'D:\Otzaria\a.db')),
      );
    });

    test('חריג עטוף ב-ParallelWaitError מזוהה', () {
      final wrapped = ParallelWaitError<List<Object?>, List<AsyncError?>>(
        <Object?>[null],
        [AsyncError(_fs(32), StackTrace.empty)],
      );
      expect(
        describeFailure(wrapped, windows: true),
        c.failureFileInUse(r'D:\Otzaria\a.db'),
      );
    });

    test('חריג בלי נתיב לא מייצר משפט שבור', () {
      const error = FileSystemException('x', '', OSError('x', 32));
      expect(knownFailureText(error, windows: true), isNull);
      final text = describeFailure(error, windows: true);
      expect(text, isNot(c.failureFileInUse('')));
      expect(text, contains('errno = 32'));
    });

    test('חריג לא מוכר בתוך עטיפה מגיע להודעה עם פרטים', () {
      final wrapped = ParallelWaitError<List<Object?>, List<AsyncError?>>(
        <Object?>[null],
        [AsyncError(StateError('boom'), StackTrace.empty)],
      );
      expect(
        describeFailure(wrapped, windows: true),
        c.failureUnknown('StateError: Bad state: boom'),
      );
    });

    test('שגיאת הרשאות עטופה שומרת את עצת ההרשאות', () {
      const denied = FileSystemException('x', r'D:\a', OSError('x', 5));
      final wrapped = ParallelWaitError<List<Object?>, List<AsyncError?>>(
        <Object?>[null, null],
        [
          AsyncError(StateError('boom'), StackTrace.empty),
          AsyncError(denied, StackTrace.empty),
        ],
      );
      final text = describeFailure(wrapped, windows: true);
      expect(text, contains('errno = 5'));
      expect(text, isNot(contains('StateError')));
    });

    test('עטיפה מקוננת מגיעה לחריג הפנימי', () {
      final inner = ParallelWaitError<List<Object?>, List<AsyncError?>>(
        <Object?>[null],
        [AsyncError(StateError('deep'), StackTrace.empty)],
      );
      final outer = ParallelWaitError<List<Object?>, List<AsyncError?>>(
        <Object?>[null],
        [AsyncError(inner, StackTrace.empty)],
      );
      expect(
        describeFailure(outer, windows: true),
        c.failureUnknown('StateError: Bad state: deep'),
      );
    });

    test('חריג רשת שאינו שקע מקבל הודעה עם פרטים', () {
      const error = HttpException('bad');
      final text = describeFailure(error);
      expect(text, c.failureUnknown('HttpException: $error'));
    });
  });

  group('describeFailure — כללי', () {
    test('סיווג הורדה שומר על כשל רשת אחרי תרגום הודעת הבקר', () {
      const error = SocketException('reset');
      final failure = classifyDownloadFailure(
        failed: const [MirrorComponent.app],
        errors: {MirrorComponent.app: describeFailure(error)},
        causes: const {MirrorComponent.app: error},
        shabbat: false,
      );
      expect(failure.kind, DownloadFailureKind.network);
    });

    test('נתק רשת', () {
      expect(
        describeFailure(const SocketException('reset')),
        c.failureNetwork,
      );
      expect(
        describeFailure(TimeoutException('slow')),
        c.failureNetwork,
      );
    });

    test('rate limit של גיטהאב מוצג בניסוח שלו', () {
      final error = GithubRateLimitException(
        uri: Uri.https('api.github.com'),
        retryAfter: const Duration(minutes: 7),
      );
      expect(describeFailure(error), error.message);
    });

    test('חריג גולמי לא מוכר הופך למשפט עם פרטים לדיווח', () {
      final text = describeFailure(StateError('boom'));
      expect(text, c.failureUnknown('StateError: Bad state: boom'));
    });

    test('חריג של התוכנה שכבר מתורגם נשאר כמו שהוא', () {
      final error = Exception('כבר מנוסח');
      expect(describeFailure(error), error.toString());
      final userError = OtzariaUserError('כבר מנוסח');
      expect(describeFailure(userError), 'כבר מנוסח');
    });

    test('פרטים ארוכים נחתכים', () {
      final text = describeFailure(StateError('x' * 1000));
      expect(text, contains('…'));
      expect(text.length, lessThan(c.failureUnknown('').length + 310));
    });
  });
}
