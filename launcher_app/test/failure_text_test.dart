import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/services/failure_text.dart';
import 'package:otzaria_downloads/otzaria_downloads.dart'
    show GithubRateLimitException;
import 'package:otzaria_l10n/otzaria_l10n.dart';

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
    });

    test('פרטים ארוכים נחתכים', () {
      final text = describeFailure(StateError('x' * 1000));
      expect(text, contains('…'));
      expect(text.length, lessThan(c.failureUnknown('').length + 310));
    });
  });
}
