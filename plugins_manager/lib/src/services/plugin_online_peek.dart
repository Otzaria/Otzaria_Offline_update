import '../models/plugin_catalog.dart';
import '../models/plugin_download_filter.dart';
import '../models/plugin_version_entry.dart';
import '../models/plugins_online_status.dart';
import '../models/store_plugin.dart';
import 'plugin_mirror_store.dart';
import 'plugin_mirror_sync.dart';
import 'plugin_store_client.dart';

typedef _PluginTargets = ({
  StorePlugin plugin,
  List<PluginVersionEntry> builds,
});

/// "יש משהו חדש בחנות?" — קריאת מטא-דאטה אחת מול הקטלוג שכבר במראה, בלי
/// להוריד נכס ובלי לכתוב דבר. המקבילה של `peekLatestOnlineVersion` בספרייה,
/// והיא זו שמזינה את הנדנוד "יש עדכונים ברשת" שבדף הבית.
class PluginOnlinePeek {
  const PluginOnlinePeek({required this.client, required this.store});

  final PluginStoreClient client;
  final PluginMirrorStore store;

  /// [appVersions] — אותן גרסאות אוצריא שהסנכרון יקבל. חובה שיהיו זהות:
  /// ההצצה אמורה לדווח בדיוק על מה שסנכרון היה מביא.
  Future<PluginsOnlineStatus> peek({
    List<String> appVersions = const [],
    PluginDownloadFilter filter = PluginDownloadFilter.none,
  }) async {
    final remote = _prepare(
      await client.fetchCatalog(),
      client.baseUrl,
      appVersions,
    );
    final local = await store.load();
    final present = <String, Set<String>>{};
    final checked = <(String, String)>{};
    final pendingMedia = <String>{};
    final mirrored = {for (final plugin in local.plugins) plugin.id: plugin};
    final sync = PluginMirrorSync(client: client, store: store);
    final categoriesOf = await _unknownCategories(sync, remote, local, filter);
    for (final entry in remote) {
      final plugin = entry.plugin;
      if (!plugin.hasValidId) continue;
      final known = mirrored[plugin.id];
      final slugs = known?.categorySlugs ?? categoriesOf[plugin.id] ?? const [];
      if (!filter.allows(plugin.id, slugs)) continue;
      if (known != null) {
        final have = present.putIfAbsent(plugin.id, () => <String>{});
        for (final target in entry.builds) {
          if (checked.add((plugin.id, target.version)) &&
              await store.hasInstallableBuild(
                known.localFileFor(target.version),
              )) {
            have.add(target.version);
          }
        }
      }
      if (await sync.hasPendingMedia(plugin, known)) {
        pendingMedia.add(plugin.id);
      }
    }

    return _compare(
      remote: remote,
      local: local,
      presentBuilds: present,
      pendingMedia: pendingMedia,
      categoriesOf: categoriesOf,
      filter: filter,
    );
  }

  static List<_PluginTargets> _prepare(
    List<Map<String, dynamic>> remote,
    String baseUrl,
    List<String> appVersions,
  ) =>
      remote.map((raw) {
        final plugin = StorePlugin.fromApi(raw, baseUrl);
        return (
          plugin: plugin,
          builds: [
            if (plugin.hasValidId)
              for (final target in plugin.targetsFor(appVersions))
                if (target.downloadUrl.isNotEmpty) target,
          ],
        );
      }).toList(growable: false);

  /// ההשוואה עצמה, בלי רשת ובלי דיסק — [presentBuilds] הן, לכל מזהה תוסף,
  /// גרסאות הבילד שהקובץ שלהן נמצא בפועל במראה.
  ///
  /// השאלה הנשאלת כאן היא **בדיוק** זו של `PluginMirrorSync._plan`: לכל
  /// גרסת אוצריא שהכונן נושא נבחר הבילד התואם, ונבדק אם הוא כבר במראה.
  /// כל השוואה "חכמה" אחרת הייתה מדווחת עדכון שסנכרון לא מביא, או להפך.
  static PluginsOnlineStatus compare({
    required List<Map<String, dynamic>> remote,
    required PluginCatalog local,
    required String baseUrl,
    required Map<String, Set<String>> presentBuilds,
    List<String> appVersions = const [],
    Set<String> pendingMedia = const {},
    Map<String, List<String>> categoriesOf = const {},
    PluginDownloadFilter filter = PluginDownloadFilter.none,
  }) =>
      _compare(
        remote: _prepare(remote, baseUrl, appVersions),
        local: local,
        presentBuilds: presentBuilds,
        pendingMedia: pendingMedia,
        categoriesOf: categoriesOf,
        filter: filter,
      );

  /// שיוך לקטגוריות של תוספים שאינם במראה, כמו שהסנכרון יחשב אותו. רשת רק
  /// כשיש סינון קטגוריות ותוסף לא מוכר שעוד לא הוחלט עליו.
  static Future<Map<String, List<String>>> _unknownCategories(
    PluginMirrorSync sync,
    List<_PluginTargets> remote,
    PluginCatalog local,
    PluginDownloadFilter filter,
  ) async {
    if (filter.excludedCategories.isEmpty) return const {};
    final mirrored = {for (final plugin in local.plugins) plugin.id};
    final ids = {
      for (final entry in remote)
        if (entry.plugin.hasValidId &&
            !mirrored.contains(entry.plugin.id) &&
            !filter.decisions.containsKey(entry.plugin.id))
          entry.plugin.id,
    };
    if (ids.isEmpty) return const {};
    final slugs = <String, List<String>>{};
    for (final category in await sync.fetchCategories(ids, local)) {
      for (final id in category.pluginIds) {
        if (ids.contains(id)) (slugs[id] ??= <String>[]).add(category.slug);
      }
    }
    return slugs;
  }

  static PluginsOnlineStatus _compare({
    required List<_PluginTargets> remote,
    required PluginCatalog local,
    required Map<String, Set<String>> presentBuilds,
    required Set<String> pendingMedia,
    required Map<String, List<String>> categoriesOf,
    required PluginDownloadFilter filter,
  }) {
    final mirrored = {for (final plugin in local.plugins) plugin.id: plugin};
    final fresh = <String>[];
    final updated = <String>[];
    final missing = <String>[];
    final remoteIds = <String>{};
    int? bytes = 0;
    void fetches(Iterable<PluginVersionEntry> builds) {
      for (final build in builds) {
        final size = build.fileSize;
        bytes = size > 0 && bytes != null ? bytes! + size : null;
      }
    }

    for (final entry in remote) {
      final plugin = entry.plugin;
      remoteIds.add(plugin.id);
      if (!plugin.hasValidId) continue;

      final targets = entry.builds;
      final known = mirrored[plugin.id];
      final slugs = known?.categorySlugs ?? categoriesOf[plugin.id] ?? const [];
      final decision = filter.decide(plugin.id, slugs);
      if (decision != PluginDownloadDecision.include) {
        // סנכרון רק רושם את התוסף בקטלוג כדי שאפשר יהיה לשאול עליו.
        if (known == null && decision == PluginDownloadDecision.undecided) {
          fresh.add(plugin.name);
        }
        continue;
      }
      if (known == null) {
        // תוסף שאין לו אף בילד שירוץ על מה שבכונן אינו "חדש": סנכרון לא
        // יביא לו כלום, וההצצה חייבת לומר את מה שהסנכרון יעשה.
        if (targets.isNotEmpty ||
            plugin.remoteDownloadUrl.isEmpty ||
            pendingMedia.contains(plugin.id)) {
          fresh.add(plugin.name);
          fetches(targets);
        }
        continue;
      }

      final have = presentBuilds[plugin.id] ?? const <String>{};
      final stale = [
        for (final target in targets)
          if (_needsFetch(target, known, have)) target,
      ];
      if (stale.isEmpty && !pendingMedia.contains(plugin.id)) continue;
      fetches(stale);

      // **גרסה חדשה** באתר לעומת **קובץ שחסר** מהכונן. השניים נראים אחרת
      // למשתמש ולכן נספרים בנפרד: בילד שהמראה כבר מתארת כשלה (הגרסה שנרשמה
      // בקטלוג, או בילד שנרשם לו קובץ) ואינו על הדיסק הוא חוסר — נמחק, לא
      // הועתק, או הורדה שנכשלה. כל בילד אחר הוא גרסה חדשה.
      final describes = targets.any(
        (target) =>
            target.version == known.version ||
            known.localFiles.containsKey(target.version),
      );
      if (describes) {
        missing.add(plugin.name);
      } else {
        updated.add(plugin.name);
      }
    }

    final removed = [
      if (remote.isNotEmpty)
        for (final plugin in local.plugins)
          if (!remoteIds.contains(plugin.id)) plugin.name,
    ];

    return PluginsOnlineStatus(
      newPlugins: fresh,
      updatedPlugins: updated,
      missingPlugins: missing,
      removedPlugins: removed,
      totalOnline: remote.length,
      pendingBytes: bytes,
    );
  }

  static bool _needsFetch(
    PluginVersionEntry target,
    StorePlugin known,
    Set<String> have,
  ) {
    if (!have.contains(target.version)) return true;
    final local = known.localFileFor(target.version);
    return !PluginMirrorSync.buildMatches(
      target,
      local?.sourceUrl ?? _recorded(known, target.version)?.downloadUrl ?? '',
      local?.size ?? 0,
      recordedSha256: local?.sha256,
    );
  }

  static PluginVersionEntry? _recorded(StorePlugin known, String version) =>
      known.versionEntries
          .where((entry) => entry.version == version)
          .firstOrNull;
}
