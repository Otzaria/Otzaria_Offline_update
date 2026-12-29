import 'dart:convert';
import 'dart:io';

import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../otzaria_user_error.dart';

/// עותק של נתוני המשתמש של אוצריא לפני "איפוס הגדרות" של המתקין. היעד תחת
/// `backups`, שהאיפוס משאיר במקומו.
class OtzariaSettingsBackup {
  const OtzariaSettingsBackup._();

  /// בכל עומק, כי המתקין משאיר אותן בכל עומק.
  static const Set<String> _keptByReset = {'books', 'backups'};

  /// בשורש בלבד: אינדקסים ומטמונים שנבנים מחדש.
  static const Set<String> _skippedAtRoot = {
    'index',
    'vectors',
    'library_release_cache',
    'library_update_cache',
    'semantic-import',
    'logs',
  };

  /// ב-`webview2` יושבים נתוני התוספים; רק המטמונים שם מדולגים.
  static const Set<String> _browserCaches = {
    'cache',
    'code cache',
    'gpucache',
    'grshadercache',
    'shadercache',
  };

  /// התיקיות שהאיפוס ב-`otzaria.iss` מרוקן, לפי שם תיקיית הגיבוי.
  static Map<String, String> _sources(Map<String, String> environment) {
    final roaming = environment['APPDATA'];
    final local = environment['LOCALAPPDATA'];
    final common = environment['ProgramData'];
    return {
      if (roaming != null) 'roaming': p.join(roaming, 'otzaria'),
      if (common != null) 'common': p.join(common, 'otzaria'),
      if (local != null) 'local': p.join(local, 'otzaria'),
      if (roaming != null) 'example': p.join(roaming, 'com.example', 'otzaria'),
      if (local != null) 'legacy': p.join(local, 'אוצריא'),
    };
  }

  /// מחזיר את תיקיית הגיבוי, או `null` כשאין מה לגבות. כשל נזרק: בלי עותק
  /// אסור להגיע לאיפוס.
  static Future<String?> create({
    required Map<String, String> environment,
    DateTime? now,
  }) async {
    final roaming = environment['APPDATA'];
    if (roaming == null) return null;
    final stamp = (now ?? DateTime.now())
        .toIso8601String()
        .replaceAll(RegExp(r'[:.]'), '-');
    final target =
        p.join(roaming, 'otzaria', 'backups', 'before-clean-install-$stamp');

    final library = await _protectedLibrary(p.join(roaming, 'otzaria'));
    final sources = {
      for (final source in _sources(environment).entries)
        if (!_isProtected(source.value, library)) source.key: source.value,
    };
    // לפני ההעתקה: קישור אחד מבטל את ההתקנה, ואין טעם בגיבוי.
    for (final root in sources.values) {
      await _refuseLinks(root, library);
    }

    var copied = false;
    try {
      for (final source in sources.entries) {
        final dir = Directory(source.value);
        if (!await dir.exists()) continue;
        copied =
            await _copy(dir, p.join(target, source.key), library) || copied;
      }
    } catch (_) {
      await _deletePartial(target);
      rethrow;
    }
    return copied ? target : null;
  }

  /// בדיוק כמו `GetCustomLibraryPath` ב-`otzaria.iss`: הקובץ, ובהיעדרו ההעדפה.
  static Future<String> _protectedLibrary(String dataRoot) async {
    var path = await _readText(p.join(dataRoot, 'library_path.txt'));
    if (path.isEmpty) {
      final json = await _readText(p.join(dataRoot, 'shared_preferences.json'));
      try {
        if (jsonDecode(json) case final Map<String, dynamic> prefs) {
          final value =
              prefs['flutter.key-library-path'] ?? prefs['key-library-path'];
          // `\` בסוף שובר את הפענוח במתקין, והוא אינו מגן על כלום.
          if (value is String && !value.endsWith(r'\')) path = value;
        }
      } on FormatException {
        // בלי הגנה הכל מגובה.
      }
    }
    return path.endsWith(p.separator)
        ? path.substring(0, path.length - 1)
        : path;
  }

  static Future<String> _readText(String path) async {
    final file = File(path);
    if (!await file.exists()) return '';
    return utf8
        .decode(await file.readAsBytes(), allowMalformed: true)
        .replaceFirst('\uFEFF', '')
        .trim();
  }

  /// השוואת מחרוזות כמו במתקין; `p.equals` היה מגן גם על מה שהוא מוחק.
  static bool _isProtected(String path, String library) =>
      library.isNotEmpty && path.toLowerCase() == library.toLowerCase();

  /// המתקין נכנס לתוך junction ומוחק את היעד, גם בתיקיות שהגיבוי מדלג עליהן.
  static Future<void> _refuseLinks(String path, String library) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      await _refuseDirectoryLink(path);
    }
    if (type != FileSystemEntityType.directory) return;
    await for (final entry in Directory(path).list(followLinks: false)) {
      if (_isProtected(entry.path, library)) continue;
      if (_keptByReset.contains(p.basename(entry.path).toLowerCase())) continue;
      if (entry is Link) {
        await _refuseDirectoryLink(entry.path);
      } else if (entry is Directory) {
        await _refuseLinks(entry.path, library);
      }
    }
  }

  static Future<void> _refuseDirectoryLink(String path) async {
    if (await FileSystemEntity.type(path) != FileSystemEntityType.directory) {
      return;
    }
    throw OtzariaUserError(
      AppL10n.strings.appDomain.cleanInstallBlockedByLink(path),
    );
  }

  static Future<void> _deletePartial(String target) async {
    try {
      final dir = Directory(target);
      if (await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // הכשל המקורי חשוב יותר.
    }
  }

  static Future<bool> _copy(
    Directory source,
    String target,
    String library, {
    bool atRoot = true,
    bool inBrowser = false,
  }) async {
    var copied = false;
    await for (final entry in source.list(followLinks: false)) {
      if (_isProtected(entry.path, library)) continue;
      final destination = p.join(target, p.basename(entry.path));
      if (entry is Directory) {
        final name = p.basename(entry.path).toLowerCase();
        if (_keptByReset.contains(name) ||
            (atRoot && _skippedAtRoot.contains(name)) ||
            (inBrowser && _browserCaches.contains(name))) {
          continue;
        }
        copied = await _copy(
              entry,
              destination,
              library,
              atRoot: false,
              inBrowser: inBrowser || (atRoot && name == 'webview2'),
            ) ||
            copied;
      } else if (entry is File) {
        await Directory(target).create(recursive: true);
        await entry.copy(destination);
        copied = true;
      }
    }
    return copied;
  }
}
