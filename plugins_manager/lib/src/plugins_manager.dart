import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'models/plugin_catalog.dart';
import 'models/plugin_sync_outcome.dart';
import 'models/plugin_sync_progress.dart';
import 'models/plugin_version_entry.dart';
import 'models/plugins_online_status.dart';
import 'models/store_app_release.dart';
import 'models/store_plugin.dart';
import 'services/installed_plugins_registry.dart';
import 'services/installed_plugins_scanner.dart';
import 'services/plugin_build_check.dart';
import 'services/plugin_direct_installer.dart';
import 'services/plugin_manifest_reader.dart';
import 'services/plugin_mirror_store.dart';
import 'services/plugin_mirror_sync.dart';
import 'services/plugin_online_peek.dart';
import 'services/plugin_store_client.dart';
import 'services/store_app_exporter.dart';
import 'services/store_app_mirror.dart';
import 'services/store_app_release_client.dart';

/// תמונת מצב אחת של החנות, כפי שהממשק צריך אותה.
class PluginStoreView {
  const PluginStoreView({
    required this.catalog,
    required this.installed,
    required this.pluginsDir,
    this.disabled = const {},
    this.development = const {},
  });

  final PluginCatalog catalog;

  /// `manifestId -> גרסה מותקנת` מתוך ההתקנה האמיתית של אוצריא.
  final Map<String, String> installed;

  /// שורש קובצי החנות במראה — הממשק מרכיב ממנו נתיבים מוחלטים לתמונות.
  final String pluginsDir;

  final Set<String> disabled;
  final Set<String> development;
}

/// נקודת הכניסה היחידה שמודול ה-UI אמור להשתמש בה לחנות התוספים.
///
/// שני מסלולים, כמו בכל שאר הריפו: **סנכרון** ([sync]) רץ במחשב שיש בו
/// אינטרנט וממלא את המראה, ואילו **טעינה והתקנה** ([load], [directInstall])
/// עובדות מול המראה בלבד ולכן פועלות במחשב לא-מקוון.
///
/// תיקיית המראה נמסרת כ-callback כדי שהחבילה לא תצטרך להכיר את מבנה
/// התיקיות של הלאנצ'ר. בפועל הלאנצ'ר מחזיר נתיב קבוע לצד קובץ ההרצה.
///
/// ```dart
/// final manager = PluginsManager(
///   resolveMirrorDir: () async => p.join(appPaths.dataDir, 'mirror'),
/// );
/// final view = await manager.load();          // מקומי בלבד
/// await manager.sync(onProgress: print);      // דורש אינטרנט
/// await manager.directInstall(view.catalog.plugins.first);
/// ```
class PluginsManager {
  PluginsManager({
    required this.resolveMirrorDir,
    this.resolvePluginsDir,
    this.otzariaLaunchPath,
    this.locatePluginsDb,
    String baseUrl = PluginStoreClient.defaultBaseUrl,
    http.Client? httpClient,
  }) : _client = PluginStoreClient(baseUrl: baseUrl, client: httpClient);

  /// שורש המראה — הקטלוג יושב תחת `<mirrorDir>/plugins/`.
  final Future<String> Function() resolveMirrorDir;

  /// דריסה של תיקיית התוספים של אוצריא, לבדיקות. הלאנצ'ר אינו מעביר אותה:
  /// המיקום מתגלה אוטומטית ואין הגדרת נתיבים בממשק.
  final Future<String?> Function()? resolvePluginsDir;

  /// נתיב ההפעלה של אוצריא שהלאנצ'ר זיהה. ממנו נגזרת תיקיית התוספים של
  /// התקנה ניידת ([InstalledPluginsScanner]), ואליו נמסרת ההתקנה הישירה
  /// ([PluginDirectInstaller]). `null` = ברירות המחדל של הפלטפורמה ומטפל
  /// הפרוטוקול, כמו קודם.
  final Future<String?> Function()? otzariaLaunchPath;

  final Future<String?> Function(String dataRoot)? locatePluginsDb;

  final PluginStoreClient _client;

  Duration _networkTimeout = const Duration(seconds: 20);

  set networkTimeout(Duration value) {
    _client.timeout = value;
    _networkTimeout = value;
  }

  Future<void> _catalogLock = Future<void>.value();

  Future<T> _withCatalogLock<T>(Future<T> Function() action) {
    final result = _catalogLock.then((_) => action());
    _catalogLock = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  Future<PluginMirrorStore> _store() async =>
      PluginMirrorStore(await resolveMirrorDir());

  /// קורא את הקטלוג המקומי וסורק את ההתקנה האמיתית. **לא נוגע ברשת** —
  /// זו הפעולה שרצה בפתיחת המסך.
  Future<PluginStoreView> load() async {
    final store = await _store();
    final installed = await scanInstalled();

    return PluginStoreView(
      catalog: await store.load(),
      installed: installed.versions,
      pluginsDir: store.pluginsDir,
      disabled: installed.disabled,
      development: installed.development,
    );
  }

  Future<String?> otzariaDataRoot() async {
    final installed = InstalledPluginsScanner(
      customPluginsDir: await resolvePluginsDir?.call(),
      otzariaLaunchPath: await otzariaLaunchPath?.call(),
    ).resolveInstalledDir();
    return installed == null ? null : p.dirname(p.dirname(installed));
  }

  Future<InstalledPluginsState> scanInstalled() async =>
      InstalledPluginsScanner(
        customPluginsDir: await resolvePluginsDir?.call(),
        otzariaLaunchPath: await otzariaLaunchPath?.call(),
        locatePluginsDb: locatePluginsDb,
      ).scanState();

  /// מסנכרן את הקטלוג והקבצים מהאתר אל המראה. דורש אינטרנט. מוריד **רק**
  /// את מה שחסר או השתנה — ראו [PluginSyncOutcome].
  ///
  /// [appVersions] הן גרסאות אוצריא שהכונן נושא; לכל אחת יורד בילד התוסף
  /// שתואם לה. ראו `plugin_compatibility.dart`.
  Future<PluginSyncOutcome> sync({
    List<String> appVersions = const [],
    void Function(PluginSyncProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final store = await _store();
    final sync = PluginMirrorSync(
      client: _client,
      store: store,
      catalogGuard: _withCatalogLock,
    );
    return sync.sync(
      appVersions: appVersions,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  /// בודק ברשת אם יש בחנות תוסף חדש או גרסה חדשה — **בקשה קלה אחת**, בלי
  /// להוריד קובץ ובלי לגעת במראה. זורק כמו [sync] כשאין רשת; המתקשר הוא
  /// שמחליט שזה מצב תקין.
  ///
  /// [appVersions] חייבות להיות אותן גרסאות ש-[sync] יקבל.
  Future<PluginsOnlineStatus> peekOnlineUpdates({
    List<String> appVersions = const [],
  }) async =>
      PluginOnlinePeek(
        client: _client,
        store: await _store(),
      ).peek(appVersions: appVersions);

  static String storeAppDirIn(String mirrorRootDir) =>
      p.join(mirrorRootDir, 'store-app');

  static List<String> mirrorDirsIn(String mirrorRootDir) => [
        PluginMirrorStore(mirrorRootDir).pluginsDir,
        storeAppDirIn(mirrorRootDir),
      ];

  Future<StoreAppMirror> _appMirror() async => StoreAppMirror(
        mirrorDir: storeAppDirIn(await resolveMirrorDir()),
        connectTimeout: _networkTimeout,
      );

  Future<StoreAppRelease?> peekStoreApp() async {
    final mirror = await _appMirror();
    final client = StoreAppReleaseClient(timeout: _networkTimeout);
    try {
      final latest = await client.fetchLatestStable();
      if (latest == null) return null;
      final current = await mirror.load();
      if (current != null &&
          current.release.version >= latest.version &&
          await mirror.verify(current)) {
        return null;
      }
      return latest;
    } finally {
      client.dispose();
      mirror.dispose();
    }
  }

  /// מוריד את [release] אל `mirror/store-app/`. **דורש אינטרנט**, ולכן
  /// נקרא רק אחרי ש-[peekStoreApp] מצא גרסה חדשה — אין כאן "בדוק ואז
  /// הורד", כדי שהורדה שאין בה חדש לא תיגע ברשת בכלל.
  Future<MirroredStoreApp> syncStoreApp(
    StoreAppRelease release, {
    void Function(int received, int total)? onProgress,
  }) async {
    final mirror = await _appMirror();
    try {
      return await mirror.sync(release, onProgress: onProgress);
    } finally {
      mirror.dispose();
    }
  }

  /// מה שיושב במראה, בלי רשת — `null` כשאין מה לייצא.
  Future<MirroredStoreApp?> loadStoreApp() async {
    final mirror = await _appMirror();
    try {
      return await mirror.load();
    } finally {
      mirror.dispose();
    }
  }

  /// מעתיק את תוכנת החנות ואת כל התוספים שבמראה אל [destinationDir].
  /// **אינו נוגע ברשת** — ראו [StoreAppExporter].
  Future<StoreAppExportOutcome> exportStoreApp(
    String destinationDir, {
    void Function(StoreAppExportProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final mirror = await _appMirror();
    try {
      return await StoreAppExporter(
        store: await _store(),
        appMirror: mirror,
      ).exportTo(
        destinationDir,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    } finally {
      mirror.dispose();
    }
  }

  /// נתיב מוחלט לנכס שנשמר בקטלוג כנתיב יחסי, או null אם אין נכס.
  Future<String?> assetPath(String? relativePath) async {
    if (relativePath == null ||
        relativePath.isEmpty ||
        !PluginMirrorStore.isSafeRelative(relativePath)) {
      return null;
    }
    return (await _store()).absolutePath(relativePath);
  }

  Future<PluginInstallResult> saveCopy(
    StorePlugin plugin,
    String destPath, {
    String? appVersion,
  }) async {
    final store = await _store();
    final version = plugin.installTarget(appVersion)?.version;
    final local = plugin.localFileFor(version);
    final strings = AppL10n.strings.pluginsDomain;
    if (local == null || !await store.hasFileFor(plugin, version)) {
      return PluginInstallResult.failure(strings.fileNotAvailableSyncFirst);
    }

    try {
      await File(store.absolutePath(local.relativePath)).copy(destPath);
      return const PluginInstallResult.ok();
    } catch (e) {
      return PluginInstallResult.failure(strings.saveFailed('$e'));
    }
  }

  /// שם הקובץ המוצע לשמירה, לפי מה שהאתר החזיר ב-`Content-Disposition`.
  String suggestedFileName(StorePlugin plugin, {String? appVersion}) {
    final local =
        plugin.localFileFor(plugin.installTarget(appVersion)?.version) ??
            plugin.anyLocalFile;
    return local?.fileName ?? '${plugin.name}${local?.ext ?? '.otzplugin'}';
  }

  Future<PluginInstallResult> directInstall(
    StorePlugin plugin, {
    String? appVersion,
    void Function(StorePlugin updated)? onPluginUpdated,
  }) async {
    final store = await _store();
    final strings = AppL10n.strings.pluginsDomain;

    final target = plugin.installTarget(appVersion);
    if (target == null) {
      return PluginInstallResult.failure(strings.noCompatibleBuild);
    }

    var local = plugin.localFileFor(target.version);
    if (local == null || !await store.hasFileFor(plugin, target.version)) {
      try {
        local = await _fetchMissingFile(store, plugin, target, onPluginUpdated);
      } on PluginStoreShabbatException catch (e) {
        return PluginInstallResult.failure(e.message);
      }
      if (local == null) {
        return PluginInstallResult.failure(strings.pluginFileNotAvailable);
      }
    }

    final path = store.absolutePath(local.relativePath);
    if (!await PluginBuildCheck.verifyLocal(
      path,
      local: local,
      target: target,
      expectedId: plugin.manifestId,
    )) {
      return PluginInstallResult.failure(strings.localPluginFileCorrupt);
    }

    return PluginDirectInstaller.install(
      path,
      otzariaLaunchPath: await otzariaLaunchPath?.call(),
    );
  }

  Future<PluginLocalFile?> _fetchMissingFile(
    PluginMirrorStore store,
    StorePlugin plugin,
    PluginVersionEntry target,
    void Function(StorePlugin updated)? onPluginUpdated,
  ) async {
    if (target.downloadUrl.isEmpty) return null;

    if (!plugin.hasValidId) return null;

    try {
      final current = (await store.load())
          .plugins
          .where((entry) => entry.id == plugin.id)
          .firstOrNull;
      final known = current?.localFileFor(target.version);
      if (known != null && await store.hasFileFor(current!, target.version)) {
        return known;
      }

      await Directory(store.pluginDir(plugin.id)).create(recursive: true);
      Map<String, dynamic>? manifest;
      final asset = await _client.downloadAsset(
        target.downloadUrl,
        store.pluginFilePathNoExt(plugin.id, target.version),
        preferredExt: PluginMirrorStore.pluginFileExt,
        requiredExt: PluginMirrorStore.pluginFileExt,
        expectedSize: target.fileSize,
        expectedSha256: target.sha256,
        rejection: (path) async {
          final read = await PluginManifestReader.readWithRetry(path);
          manifest = read.manifest;
          final rejected = PluginMirrorSync.buildRejection(
            manifest,
            target,
            plugin.manifestId,
          );
          if (rejected != null && manifest == null) {
            return AppL10n.strings.pluginsDomain.downloadedFileNotPluginDetail(
              PluginManifestReader.describeFile(path, read.failure),
            );
          }
          return rejected;
        },
      );

      final file = PluginLocalFile(
        relativePath: store.relativePath(asset.path),
        fileName: asset.originalName ?? '${plugin.name}${asset.ext}',
        ext: asset.ext,
        size: asset.size,
        sourceUrl: target.downloadUrl,
        targetedAt: DateTime.now(),
        sha256: target.sha256,
      );
      final updated = await _withCatalogLock<StorePlugin?>(() async {
        final catalog = await store.load();
        final base =
            catalog.plugins.where((entry) => entry.id == plugin.id).firstOrNull;
        if (base == null) return null;
        final next = base.copyWith(
          localFiles: {...base.localFiles, target.version: file},
          manifestId: base.manifestId ?? PluginManifestReader.idOf(manifest),
        );
        await store.save(
          PluginCatalog(
            lastSync: catalog.lastSync,
            plugins: [
              for (final entry in catalog.plugins)
                entry.id == next.id ? next : entry,
            ],
            categories: catalog.categories,
            home: catalog.home,
          ),
        );
        return next;
      });
      if (updated != null) onPluginUpdated?.call(updated);
      return file;
    } on PluginStoreShabbatException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  /// פותח קישור חיצוני (עמוד המקור של התוסף) בדפדפן ברירת המחדל — אותו
  /// מנגנון מסירה למערכת ההפעלה כמו ההתקנה הישירה.
  Future<PluginInstallResult> openExternalUrl(String url) =>
      PluginDirectInstaller.openExternalUrl(url);

  void dispose() => _client.dispose();
}
