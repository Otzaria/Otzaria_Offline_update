import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:path/path.dart' as p;

import '../models/plugin_catalog.dart';
import '../models/store_plugin.dart';
import 'plugin_trust_sidecar.dart';

/// שכבת האחסון של החנות בתוך המראה האופליינית.
///
/// המבנה נשמר **בתוך** תיקיית המראה הקיימת של הספרייה, כך שהעתקה אחת
/// ל-USB מעבירה גם ספרייה וגם תוספים:
///
/// ```
/// <mirrorDir>/plugins/catalog.json
/// <mirrorDir>/plugins/files/<pluginId>/{image.*, screenshot-N.*, plugin-<version>.otzplugin}
/// ```
///
/// **קובץ לכל בילד**, כי הכונן נושא עד שתי גרסאות של אוצריא ולכל אחת עשוי
/// להתאים בילד אחר של אותו תוסף. `plugin.otzplugin` בלי גרסה הוא השם הישן
/// ונשאר קריא — ראו `StorePlugin.fromJson`.
///
/// כל הנתיבים בקטלוג נשמרים **יחסית** ל-`plugins/`, כדי שהמראה תעבוד גם
/// כשהיא נפתחת מאות כונן אחרת.
class PluginMirrorStore {
  const PluginMirrorStore(this.mirrorDir);

  /// שורש המראה — `<dataDir>/mirror` בלאנצ'ר, כלומר שכנה של מראת הספרייה
  /// ושל מראת התוכנה תחת אותה תיקייה שצמודה לקובץ ההרצה.
  final String mirrorDir;

  static const String catalogFileName = 'catalog.json';
  static const String pluginFileExt = '.otzplugin';

  String get pluginsDir => p.join(mirrorDir, 'plugins');
  String get filesDir => p.join(pluginsDir, 'files');
  String get catalogPath => p.join(pluginsDir, catalogFileName);

  String pluginDir(String pluginId) {
    if (!StorePlugin.isValidId(pluginId)) {
      throw ArgumentError.value(pluginId, 'pluginId');
    }
    return p.join(filesDir, pluginId);
  }

  /// נתיב מוחלט לנכס שנשמר בקטלוג כנתיב יחסי.
  String absolutePath(String relativePath) =>
      resolveAgainst(pluginsDir, relativePath);

  /// הנתיב היחסי שיש לשמור בקטלוג עבור קובץ מוחלט שירד. **תמיד עם `/`**,
  /// כדי שקטלוג שנכתב בווינדוס ייקרא נכון גם כשהמראה נפתחת ב-macOS.
  String relativePath(String absolute) =>
      p.relative(absolute, from: pluginsDir).replaceAll(r'\', '/');

  /// מרכיב נתיב מוחלט מנתיב יחסי בסגנון POSIX שנשמר בקטלוג. חשוף כ-static
  /// כדי שגם שכבת ה-UI תוכל לבנות נתיבי תמונות בלי לגשת לדיסק.
  static String resolveAgainst(String root, String relativePath) {
    if (!isSafeRelative(relativePath)) {
      throw ArgumentError.value(relativePath, 'relativePath');
    }
    return p.joinAll([
      root,
      ...relativePath.split('/').where((s) => s.isNotEmpty),
    ]);
  }

  static bool isSafeRelative(String relativePath) =>
      !relativePath.contains('\\') &&
      !relativePath.contains(':') &&
      !relativePath.split('/').contains('..');

  Future<void> ensureDirs() async {
    await Directory(filesDir).create(recursive: true);
  }

  /// קורא את הקטלוג. קובץ חסר או פגום מחזיר קטלוג ריק — זה המצב התקין
  /// לפני הסנכרון הראשון.
  Future<PluginCatalog> load() async {
    try {
      final file = File(catalogPath);
      if (!await file.exists()) return PluginCatalog.empty;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return PluginCatalog.empty;
      return PluginCatalog.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return PluginCatalog.empty;
    }
  }

  Future<void> save(PluginCatalog catalog) async {
    await ensureDirs();
    await writeStringAtomically(
      catalogPath,
      const JsonEncoder.withIndent('  ').convert(catalog.toJson()),
    );
  }

  /// האם הנכס (תמונה / צילום מסך) שנשמר בקטלוג קיים בפועל על הדיסק.
  Future<bool> hasAsset(String? relativePath) async =>
      relativePath != null &&
      relativePath.isNotEmpty &&
      isSafeRelative(relativePath) &&
      await File(absolutePath(relativePath)).exists();

  Future<bool> hasFileFor(StorePlugin plugin, String? version) async {
    final relativePath = plugin.localFileFor(version)?.relativePath;
    return relativePath != null &&
        relativePath.toLowerCase().endsWith(pluginFileExt) &&
        await hasAsset(relativePath);
  }

  Future<bool> hasBuild(PluginLocalFile? file) async {
    if (file == null ||
        file.relativePath.isEmpty ||
        !isSafeRelative(file.relativePath)) {
      return false;
    }
    final stat = await File(absolutePath(file.relativePath)).stat();
    return stat.type == FileSystemEntityType.file &&
        (file.size <= 0 || stat.size == file.size);
  }

  Future<bool> hasInstallableBuild(PluginLocalFile? file) async =>
      file != null &&
      file.relativePath.toLowerCase().endsWith(pluginFileExt) &&
      await hasBuild(file);

  /// שם הקובץ (בלי סיומת) של בילד מסוים בתוך תיקיית התוסף. הגרסה נכנסת
  /// לשם כדי ששני בילדים של אותו תוסף יוכלו לשכון זה לצד זה.
  String pluginFilePathNoExt(String pluginId, String version) =>
      p.join(pluginDir(pluginId), 'plugin-${sanitizeVersion(version)}');

  /// גרסאות תוסף הן semver ולכן בטוחות לשמות קבצים, אבל שם קובץ נבנה כאן
  /// מנתון שמגיע מהרשת — כל מה שאינו אות/ספרה/`.`/`-`/`+` מוחלף.
  static String sanitizeVersion(String version) =>
      version.replaceAll(RegExp(r'[^A-Za-z0-9.+_-]'), '_');

  /// מוחק קובצי בילד שכבר אינם בקטלוג — כשגרסת אוצריא שבכונן זזה, הבילד
  /// שהתאים לקודמת אינו נחוץ עוד, וכונן נייד אינו המקום לצבור אותם.
  /// מחזיר כמה נמחקו.
  Future<int> pruneUnusedFiles(StorePlugin plugin) async {
    final dir = Directory(pluginDir(plugin.id));
    if (!await dir.exists()) return 0;

    final keep = {
      for (final path in await pendingFilesFor(plugin))
        p.normalize(path).toLowerCase(),
      for (final file in plugin.localFiles.values)
        if (isSafeRelative(file.relativePath)) ...[
          p.normalize(absolutePath(file.relativePath)).toLowerCase(),
          p
              .normalize(
                  PluginTrustSidecar.pathFor(absolutePath(file.relativePath)))
              .toLowerCase(),
        ],
      for (final media in [plugin.imagePath, ...plugin.screenshotPaths])
        if (media != null && isSafeRelative(media))
          p.normalize(absolutePath(media)).toLowerCase(),
    };
    var removed = 0;
    await for (final entry in dir.list()) {
      if (entry is! File) continue;
      final name = p.basename(entry.path).toLowerCase();
      if (!name.startsWith('plugin') &&
          !name.startsWith('image.') &&
          !name.startsWith('screenshot-')) {
        continue;
      }
      if (keep.contains(p.normalize(entry.path).toLowerCase())) continue;
      try {
        await entry.delete();
        removed++;
      } catch (_) {
        // קובץ נעול (אנטי-וירוס, העתקה שרצה) — לא סיבה להפיל סנכרון.
      }
    }
    return removed;
  }

  /// מיישר את ה-`.otztrust` שליד כל ארכיון לאסימון שבקטלוג: כותב, מעדכן או
  /// מוחק. קובץ נעול מדולג ומתיישר בסנכרון הבא.
  Future<void> syncTrustSidecars(StorePlugin plugin) async {
    if (plugin.trustToken == null && !plugin.trustMarksKnown) return;
    for (final entry in plugin.localFiles.entries) {
      if (!await hasInstallableBuild(entry.value)) continue;
      try {
        await PluginTrustSidecar.sync(
          absolutePath(entry.value.relativePath),
          plugin.trustToken,
          version: entry.key,
        );
      } on FileSystemException {
        continue;
      }
    }
  }

  /// החלקיים אינם קובצי התקנה, אבל סנכרון שנכשל צריך לשמור אותם להמשך.
  Future<Set<String>> pendingFilesFor(StorePlugin plugin) =>
      pendingDownloadFiles(Directory(pluginDir(plugin.id)), {
        for (final version in plugin.versionEntries) version.downloadUrl,
        plugin.remoteDownloadUrl,
        plugin.remoteImageUrl,
        ...plugin.remoteScreenshotUrls,
      });
}
