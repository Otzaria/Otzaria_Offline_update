import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'models/plugin_catalog.dart';
import 'models/plugin_download_filter.dart';
import 'models/plugin_filter_impact.dart';
import 'models/plugin_selection_snapshot.dart';
import 'models/plugin_service.dart';
import 'models/plugin_sync_outcome.dart';
import 'models/plugin_sync_progress.dart';
import 'models/plugin_version_entry.dart';
import 'models/plugins_online_status.dart';
import 'models/store_app_release.dart';
import 'models/store_plugin.dart';
import 'services/installed_plugins_registry.dart';
import 'services/installed_plugins_scanner.dart';
import 'services/plugin_build_check.dart';
import 'services/plugin_compatibility.dart';
import 'services/plugin_direct_installer.dart';
import 'services/plugin_download_filter_store.dart';
import 'services/plugin_manifest_reader.dart';
import 'services/plugin_mirror_store.dart';
import 'services/plugin_mirror_sync.dart';
import 'services/plugin_online_peek.dart';
import 'services/plugin_service_detector.dart';
import 'services/plugin_service_installer.dart';
import 'services/plugin_service_mirror.dart';
import 'services/plugin_store_client.dart';
import 'services/plugin_trust_sidecar.dart';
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
    this.installedSource = '',
  });

  final PluginCatalog catalog;

  /// `manifestId -> גרסה מותקנת` מתוך ההתקנה האמיתית של אוצריא.
  final Map<String, String> installed;

  /// שורש קובצי החנות במראה — הממשק מרכיב ממנו נתיבים מוחלטים לתמונות.
  final String pluginsDir;

  final Set<String> disabled;
  final Set<String> development;
  final String installedSource;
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

  // נוצר רק בשימוש ומתאפס כשמתפנה: Future מוכן מהבנאי נתקע כשהמנהל נבנה
  // באזור אחר (בדיקות testWidgets) והנעילה נלקחת מתוך runAsync.
  Future<void>? _catalogLock;

  Future<T> _withCatalogLock<T>(Future<T> Function() action) {
    final previous = _catalogLock;
    final result = previous == null ? action() : previous.then((_) => action());
    late final Future<void> released;
    released = result.then((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_catalogLock, released)) _catalogLock = null;
    });
    _catalogLock = released;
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
      installedSource: installed.source,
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
    PluginSyncProgress? done;
    final outcome = await sync.sync(
      appVersions: appVersions,
      onProgress: (progress) {
        if (progress.phase == PluginSyncPhase.done) {
          done = progress;
        } else {
          onProgress?.call(progress);
        }
      },
      isCancelled: isCancelled,
      filter: await _loadFilter(store),
    );
    if (outcome.cancelled || outcome.hasStorageFailure) {
      if (done case final progress?) onProgress?.call(progress);
      return outcome;
    }

    final services = await PluginServiceSync(
      client: _client,
      mirror: PluginServiceMirror(store),
    ).sync(
      outcome.catalog.plugins,
      isCancelled: isCancelled,
      onProgress: onProgress,
      onWarning: (message) => onProgress?.call(
        PluginSyncProgress(phase: PluginSyncPhase.warning, message: message),
      ),
    );
    if (!services.cancelled && services.storageFailure == null) {
      if (done case final progress?) onProgress?.call(progress);
    }
    return PluginSyncOutcome(
      catalog: outcome.catalog,
      fetched: outcome.fetched,
      skipped: outcome.skipped,
      failed: {...outcome.failed, ...services.failed}.toList(),
      serviceInstallersFetched: services.fetched,
      incompleteMedia: outcome.incompleteMedia,
      pendingPlugins: {...outcome.pendingPlugins, ...services.failedPlugins},
      storageFailure: outcome.storageFailure ?? services.storageFailure,
      incompatible: outcome.incompatible,
      versionMismatches: outcome.versionMismatches,
      cancelled: outcome.cancelled || services.cancelled,
      filteredOut: outcome.filteredOut,
    );
  }

  /// פרטי השירות של תוסף כפי שנשמרו במראה, או `null`. מקומי בלבד.
  Future<PluginServiceInfo?> loadServiceInfo(String pluginId) async =>
      StorePlugin.isValidId(pluginId)
          ? PluginServiceMirror(await _store()).load(pluginId)
          : null;

  /// הקובץ של מתקין השירות שמתאים למחשב הזה ושקיים במראה, או `null`.
  Future<ServiceInstallerFile?> serviceInstallerFor(
      PluginServiceInfo info) async {
    final mirror = PluginServiceMirror(await _store());
    final os = Platform.operatingSystem;
    final candidates = [
      for (final file in info.current.forOs(os))
        if (await mirror.existingFile(info.pluginId, file) != null) file,
    ];
    return PluginServiceInstaller.pick(candidates, os);
  }

  Future<ServiceDetection> detectService(PluginServiceInfo info) {
    final detector = PluginServiceDetector();
    return detector.detect(info).whenComplete(detector.dispose);
  }

  /// מריץ את מתקין השירות. זורק [PluginServiceInstallException].
  Future<void> installService(
      PluginServiceInfo info, ServiceInstallerFile selected) async {
    final t = AppL10n.strings.pluginsDomain;
    final mirror = PluginServiceMirror(await _store());
    final latest = await mirror.load(info.pluginId);
    if (latest != info ||
        !info.current.installers.contains(selected) ||
        PluginServiceInstaller.pick([selected], Platform.operatingSystem) ==
            null) {
      throw PluginServiceInstallException(t.serviceInstallerNotOnDrive);
    }
    final file = await mirror.existingFile(info.pluginId, selected);
    if (file == null) {
      throw PluginServiceInstallException(t.serviceInstallerNotOnDrive);
    }
    if (!await PluginServiceMirror.matchesDigest(file, selected)) {
      throw PluginServiceInstallException(t.downloadedFileHashMismatch);
    }
    await PluginServiceInstaller().install(file);
  }

  /// בודק ברשת אם יש בחנות תוסף חדש או גרסה חדשה — **בקשה קלה אחת**, בלי
  /// להוריד קובץ ובלי לגעת במראה. זורק כמו [sync] כשאין רשת; המתקשר הוא
  /// שמחליט שזה מצב תקין.
  ///
  /// [appVersions] חייבות להיות אותן גרסאות ש-[sync] יקבל.
  Future<PluginsOnlineStatus> peekOnlineUpdates({
    List<String> appVersions = const [],
  }) async {
    final store = await _store();
    return PluginOnlinePeek(client: _client, store: store).peek(
      appVersions: appVersions,
      filter: await _loadFilter(store),
    );
  }

  Future<PluginDownloadFilter> loadDownloadFilter() async =>
      _loadFilter(await _store());

  /// תחת נעילת הקטלוג: ב-Windows קריאה פתוחה מכשילה את המחיקה שבשמירה.
  Future<PluginDownloadFilter> _loadFilter(PluginMirrorStore store) =>
      _withCatalogLock(
          () => PluginDownloadFilterStore(store.pluginsDir).load());

  /// כתובת מוחלטת לנכס שהאתר החזיר — להצגת תמונות מרוחקות.
  String absoluteUrl(String url) => _client.absolute(url);

  /// מה שהאתר מציע עכשיו, לבחירת התוספים. **רשת בלבד, לא נכתב דבר.** זורק
  /// כמו [sync] כשאין רשת; כשל בקטגוריות אינו זורק ונופל לקטגוריות המראה.
  Future<PluginSelectionSnapshot> fetchSelection() async {
    final store = await _store();
    final (plugins: remote, :onlineOnlyIds, onlineOnlyVersions: _) =
        await _client.fetchCatalogSplit();
    final local = await store.load();
    if (remote.isEmpty && onlineOnlyIds.isEmpty && local.plugins.isNotEmpty) {
      throw StateError(AppL10n.strings.pluginsDomain.syncEmptyCatalogRejected);
    }
    final raws = [
      for (final raw in remote)
        if (raw['id'] is String && StorePlugin.isValidId(raw['id'] as String))
          raw,
    ];
    final fetchedIds = {for (final raw in raws) raw['id'] as String};
    final categories = await PluginMirrorSync(client: _client, store: store)
        .fetchCategories(fetchedIds, local);
    final slugs = <String, List<String>>{};
    for (final category in categories) {
      for (final id in category.pluginIds) {
        if (!fetchedIds.contains(id)) continue;
        (slugs[id] ??= <String>[]).add(category.slug);
      }
    }
    return PluginSelectionSnapshot(
      plugins: [
        for (final raw in raws)
          StorePlugin.fromApi(raw, _client.baseUrl).copyWith(
            categorySlugs: slugs[raw['id'] as String] ?? const [],
          ),
      ],
      categories: [
        for (final category in categories)
          category.copyWith(
            pluginIds: [
              for (final id in category.pluginIds)
                if (fetchedIds.contains(id)) id,
            ],
          ),
      ],
      filter: await _loadFilter(store),
      onDrive: {
        for (final plugin in local.plugins)
          if (!plugin.filteredOut && plugin.localFiles.isNotEmpty) plugin.id,
      },
    );
  }

  /// מה יימחק מהכונן אם [next] ייכנס לתוקף. מקומי בלבד.
  Future<PluginFilterImpact> downloadFilterImpact(
    PluginDownloadFilter next,
  ) async {
    final store = await _store();
    return _impactOf(store, await store.load(), next);
  }

  Future<PluginFilterImpact> _impactOf(
    PluginMirrorStore store,
    PluginCatalog catalog,
    PluginDownloadFilter next,
  ) async {
    final removed = <({String id, String name, int bytes})>[];
    for (final plugin in catalog.plugins) {
      if (!plugin.hasValidId || next.allows(plugin.id, plugin.categorySlugs)) {
        continue;
      }
      final bytes = await _dirBytes(Directory(store.pluginDir(plugin.id))) +
          await _dirBytes(
              Directory(PluginServiceMirror(store).dirFor(plugin.id)));
      if (bytes > 0 || _hasRecordedFiles(plugin)) {
        removed.add((id: plugin.id, name: plugin.name, bytes: bytes));
      }
    }
    return PluginFilterImpact(removed);
  }

  static bool _hasRecordedFiles(StorePlugin plugin) =>
      plugin.localFiles.isNotEmpty ||
      plugin.imagePath != null ||
      plugin.screenshotPaths.isNotEmpty;

  static Future<int> _dirBytes(Directory dir) async {
    var total = 0;
    try {
      if (!await dir.exists()) return 0;
      await for (final entry in dir.list(recursive: true, followLinks: false)) {
        if (entry is File) total += await entry.length();
      }
    } on FileSystemException {
      // תיקייה שנעלמה או נעולה באמצע הספירה — המספר להערכה בלבד.
    }
    return total;
  }

  /// שומר את [next] ומוחק מהכונן את הנגרעים, בלי רשת. [confirmedRemovals]
  /// שאינו מכסה את המחיקות כעת: [PluginFilterImpactChanged], בלי לכתוב דבר.
  Future<PluginFilterImpact> applyDownloadFilter(
    PluginDownloadFilter next, {
    Set<String>? confirmedRemovals,
  }) async {
    final store = await _store();
    return _withCatalogLock(() async {
      final catalog = await store.load();
      final impact = await _impactOf(store, catalog, next);
      if (confirmedRemovals != null &&
          impact.removed
              .any((entry) => !confirmedRemovals.contains(entry.id))) {
        throw PluginFilterImpactChanged();
      }
      await PluginDownloadFilterStore(store.pluginsDir).save(next);

      var changed = false;
      final plugins = <StorePlugin>[];
      for (final plugin in catalog.plugins) {
        final allowed =
            !plugin.hasValidId || next.allows(plugin.id, plugin.categorySlugs);
        if (!allowed && (!plugin.filteredOut || _hasRecordedFiles(plugin))) {
          changed = true;
          plugins.add(
            plugin.copyWith(
              filteredOut: true,
              localFiles: const {},
              clearImagePath: true,
              screenshotPaths: const [],
            ),
          );
        } else if (allowed && plugin.filteredOut) {
          changed = true;
          plugins.add(plugin.copyWith(filteredOut: false));
        } else {
          plugins.add(plugin);
        }
      }
      if (changed) {
        await store.save(
          PluginCatalog(
            lastSync: catalog.lastSync,
            plugins: plugins,
            categories: catalog.categories,
            home: catalog.home,
          ),
        );
      }

      for (final entry in impact.removed) {
        try {
          final dir = Directory(store.pluginDir(entry.id));
          if (await dir.exists()) await dir.delete(recursive: true);
          await PluginServiceMirror(store).remove(entry.id);
        } catch (_) {
          // קובץ נעול — נשאר, והסנכרון הבא מנקה אותו.
        }
      }
      return impact;
    });
  }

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
      try {
        await PluginTrustSidecar.sync(
          destPath,
          plugin.trustToken,
          version: version!,
        );
      } on FileSystemException {
        // בלי האסימון התוסף רק ייראה לא מאומת במחשב היעד.
      }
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
      } on PluginStoreException catch (e) {
        return PluginInstallResult.failure(e.message);
      }
      if (local == null) {
        return PluginInstallResult.failure(strings.pluginFileNotAvailable);
      }
    }

    return _installLocalBuild(store, plugin, local, target,
        trustFromCatalog: true);
  }

  /// בילד שאינו ה-[installTarget], רק מהכונן ובלי הורדה. אוצריא דוחה בעצמה
  /// גרסה ישנה מהמותקנת.
  Future<PluginInstallResult> installStoredVersion(
    StorePlugin plugin,
    String version, {
    String? appVersion,
  }) async {
    final store = await _store();
    final strings = AppL10n.strings.pluginsDomain;
    final target = plugin.versionEntries
        .where((entry) => entry.version == version)
        .firstOrNull;
    if (target == null ||
        plugin.hasService ||
        !target.supportsDirectInstall ||
        !isCompatibleWithApp(target, appVersion)) {
      return PluginInstallResult.failure(strings.noCompatibleBuild);
    }
    final local = plugin.localFileFor(version);
    if (local == null || !await store.hasFileFor(plugin, version)) {
      return PluginInstallResult.failure(strings.pluginFileNotAvailable);
    }
    return _installLocalBuild(store, plugin, local, target,
        trustFromCatalog: false);
  }

  Future<PluginInstallResult> _installLocalBuild(
    PluginMirrorStore store,
    StorePlugin plugin,
    PluginLocalFile local,
    PluginVersionEntry target, {
    required bool trustFromCatalog,
  }) async {
    final path = store.absolutePath(local.relativePath);
    if (!await PluginBuildCheck.verifyLocal(
      path,
      local: local,
      target: target,
      expectedId: plugin.manifestId,
    )) {
      return PluginInstallResult.failure(
          AppL10n.strings.pluginsDomain.localPluginFileCorrupt);
    }

    return PluginDirectInstaller.install(
      path,
      otzariaLaunchPath: await otzariaLaunchPath?.call(),
      trustToken: trustFromCatalog ? plugin.trustToken : null,
      trustVersion: target.version,
      trustFromCatalog: trustFromCatalog,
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
        await store.syncTrustSidecars(next);
        return next;
      });
      if (updated != null) onPluginUpdated?.call(updated);
      return file;
    } on PluginStoreException {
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
