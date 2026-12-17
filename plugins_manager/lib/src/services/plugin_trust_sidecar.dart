import 'dart:convert';
import 'dart:io';

/// הקובץ `<archive>.otztrust` שליד כל ארכיון תוסף: אסימון האמון החתום של
/// האתר. מחשב מנותק לומד ממנו בלבד אילו תוספים אומתו, ולכן הוא נוסע עם הארכיון.
abstract final class PluginTrustSidecar {
  static const String extension = '.otztrust';
  static const int maxTokenLength = 1024;

  static final RegExp _token = RegExp(r'^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$');

  static String pathFor(String archivePath) => '$archivePath$extension';

  /// האסימון כפי שהאתר שלח, או `null` כשאינו בצורת `<payload>.<signature>`.
  /// האימות הקריפטוגרפי נעשה באוצריא; כאן רק לא כותבים זבל לקובץ.
  static String? normalize(Object? value) {
    if (value is! String) return null;
    final token = value.trim();
    if (token.isEmpty || token.length > maxTokenLength) return null;
    return _token.hasMatch(token) ? token : null;
  }

  /// כותב את [token] ליד [archivePath], או מוחק קובץ ישן כשאין אסימון.
  /// מחזיר `true` כשהדיסק השתנה.
  static Future<bool> sync(String archivePath, String? token) async {
    final file = File(pathFor(archivePath));
    if (token == null) {
      if (!await file.exists()) return false;
      await file.delete();
      return true;
    }
    final bytes = ascii.encode(token);
    if (await file.exists() && _same(await file.readAsBytes(), bytes)) {
      return false;
    }
    await file.writeAsBytes(bytes, flush: true);
    return true;
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// מעתיק את הקובץ שליד [fromArchive] אל ליד [toArchive], אם יש כזה.
  static Future<void> copy(String fromArchive, String toArchive) async {
    final source = File(pathFor(fromArchive));
    if (await source.exists()) await source.copy(pathFor(toArchive));
  }
}
