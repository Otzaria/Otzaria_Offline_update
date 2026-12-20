import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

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

  /// מפענח את המטען של [token] (base64url של JSON, בלי בדיקת חתימה), או `null`.
  static Map<String, dynamic>? decodePayload(String token) {
    try {
      final payload = token.split('.').first;
      final json = jsonDecode(utf8.decode(base64Url.decode(
        base64Url.normalize(payload),
      )));
      return json is Map ? Map<String, dynamic>.from(json) : null;
    } catch (_) {
      return null;
    }
  }

  /// האם [token] הוא v2 הקשור בדיוק לארכיון ([version], [sha256] באותיות קטנות).
  static bool matchesArtifact(
    String token, {
    required String version,
    required String sha256,
  }) {
    final payload = decodePayload(token);
    return payload != null &&
        payload['v'] == 2 &&
        payload['version'] == version &&
        payload['sha256'] == sha256;
  }

  static Future<String> _hashOf(String archivePath) async =>
      (await sha256.bind(File(archivePath).openRead()).first).toString();

  /// מיישר את הקובץ שליד [archivePath] לפי [token]: כותב רק כשהאסימון קשור
  /// לגרסה [version] ולתוכן הארכיון בפועל, אחרת מוחק קובץ ישן.
  /// מחזיר `true` אם משהו השתנה.
  static Future<bool> sync(
    String archivePath,
    String? token, {
    required String version,
  }) async {
    final file = File(pathFor(archivePath));
    final payload = token == null ? null : decodePayload(token);
    if (payload == null ||
        payload['v'] != 2 ||
        payload['version'] != version ||
        payload['sha256'] != await _hashOf(archivePath)) {
      if (!await file.exists()) return false;
      await file.delete();
      return true;
    }
    final bytes = ascii.encode(token!);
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

  /// מעתיק את הקובץ של [fromArchive] אל [toArchive] רק אם האסימון שבו קשור
  /// לתוכן [toArchive] (ולגרסה [version], כשידועה); אחרת לא נכתב דבר.
  static Future<void> copy(
    String fromArchive,
    String toArchive, {
    String? version,
  }) async {
    final source = File(pathFor(fromArchive));
    if (!await source.exists()) return;
    final token = normalize(await source.readAsString());
    final payload = token == null ? null : decodePayload(token);
    if (payload == null ||
        payload['v'] != 2 ||
        payload['sha256'] != await _hashOf(toArchive) ||
        (version != null && payload['version'] != version)) {
      return;
    }
    await source.copy(pathFor(toArchive));
  }
}
