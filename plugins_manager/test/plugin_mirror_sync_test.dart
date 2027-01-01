import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';
import 'package:plugins_manager/src/services/plugin_mirror_sync.dart';
import 'package:test/test.dart';

import 'failing_disk.dart';
import 'support.dart';

/// מדמה קטלוג שנכתב לפני שהשדה `mediaVersion` נוסף.
Future<void> _dropMediaVersion(String root) async {
  final store = PluginMirrorStore(root);
  final old = await store.load();
  await store.save(
    PluginCatalog(
      lastSync: old.lastSync,
      categories: old.categories,
      home: old.home,
      plugins: [
        for (final plugin in old.plugins)
          StorePlugin.fromJson(
            plugin.toJson()
              ..remove('mediaVersion')
              ..remove('screenshotsMediaVersion'),
          ),
      ],
    ),
  );
}

Future<void> _ageTargets(
  String root,
  Duration age, {
  String? version,
}) async {
  final store = PluginMirrorStore(root);
  final old = await store.load();
  final when = DateTime.now().subtract(age);
  await store.save(
    PluginCatalog(
      lastSync: old.lastSync,
      categories: old.categories,
      home: old.home,
      plugins: [
        for (final plugin in old.plugins)
          plugin.copyWith(
            localFiles: {
              for (final entry in plugin.localFiles.entries)
                entry.key: version == null || version == entry.key
                    ? entry.value.copyWith(targetedAt: when)
                    : entry.value,
            },
          ),
      ],
    ),
  );
}

/// אתר מדומה של החנות. כל נתיב יכול לקבל סטטוס שגיאה בנפרד, כדי לבדוק
/// שכשל בחלק אחד אינו מפיל את השאר.
class _Site {
  _Site({List<Map<String, dynamic>>? plugins})
      : plugins = plugins ?? defaultPlugins();

  static List<Map<String, dynamic>> defaultPlugins({
    String versionA = '1.0.0',
    List<String>? screenshots,
  }) =>
      [
        {
          'id': 'a',
          'name': 'אלף',
          'version': versionA,
          'status': 'stable',
          'isPinned': true,
          'image': '/api/plugins/a/image',
          'screenshots': screenshots ?? const [],
          'downloadUrl': '/api/plugins/a/download',
        },
        {
          'id': 'b',
          'name': 'בית',
          'version': '2.0.0',
          'status': 'beta',
          'downloadUrl': '/api/plugins/b/download',
        },
      ];

  List<Map<String, dynamic>> plugins;

  String downloadFileName = 'plugin.otzplugin';

  /// דף הבית מחזיר תוספים רק לקטגוריות שמסומנות להצגה בו.
  Map<String, dynamic> storeHome = {
    'settings': {
      'homeTitle': 'חנות התוספים של אוצריא',
      'homeSubtitle': 'תוספים שמרחיבים את הלימוד',
    },
    'featured': [
      {'id': 'a'},
    ],
    'categories': [
      {
        'slug': 'study',
        'name': 'כלי לימוד',
        'description': 'תוספים שמסייעים בלימוד',
        'showOnHome': true,
        'homeLimit': 4,
        'plugins': [
          {'id': 'a'},
        ],
      },
    ],
    'totalPublicPlugins': 2,
  };

  Map<String, dynamic> category = {
    'slug': 'study',
    'name': 'כלי לימוד',
    'plugins': [
      {'id': 'b'},
      {'id': 'a'},
      {'id': 'נמחק'},
    ],
    'total': 3,
  };

  final Map<String, int> failures = {};
  final Map<String, List<int>> bodies = {};

  final Set<String> stalls = {};
  final List<String> requests = [];

  Future<void> Function(String path)? beforeResponse;

  List<String> requestsMatching(String suffix) =>
      requests.where((r) => r.endsWith(suffix)).toList();

  ({String id, String version}) buildOf(String path, String? pinned) {
    final ref = path.split('/')[3];
    final at = ref.indexOf('@');
    final id = at < 0 ? ref : ref.substring(0, at);
    final live = plugins.where((plugin) => plugin['id'] == id).firstOrNull;
    return (
      id: id,
      version: pinned ??
          (at < 0 ? '${live?['version'] ?? ''}' : ref.substring(at + 1)),
    );
  }

  http.Client build() => MockClient((request) async {
        final path = request.url.path;
        requests.add(path);

        final failure = failures[path];
        if (failure != null) return http.Response('nope', failure);
        final body = bodies[path];
        if (body != null) return http.Response.bytes(body, 200);

        if (stalls.contains(path)) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        if (beforeResponse != null) await beforeResponse!(path);

        if (path == '/api/plugins') return jsonResponse(plugins);
        if (path == '/api/plugins/store-home') return jsonResponse(storeHome);
        if (path.startsWith('/api/plugins/categories/')) {
          return jsonResponse(category);
        }
        if (path.endsWith('/download')) {
          final build = buildOf(path, request.url.queryParameters['version']);
          return http.Response.bytes(
            pluginBytes(
              '{"id":"manifest-${build.id}","version":"${build.version}"}',
            ),
            200,
            headers: {
              'content-disposition':
                  "attachment; filename*=UTF-8''$downloadFileName",
            },
          );
        }
        return http.Response.bytes(
          const [137, 80, 78, 71, 13, 10, 26, 10],
          200,
          headers: {'content-type': 'image/png'},
        );
      });
}

void main() {
  sandboxRealDataRoot();
  late Directory temp;
  final strings = AppL10n.strings.pluginsDomain;

  setUp(() => temp = createTempDir());
  tearDown(() => deleteTempDir(temp));

  PluginsManager manager(_Site site) => PluginsManager(
        resolveMirrorDir: () async => temp.path,
        resolvePluginsDir: () async => p.join(temp.path, 'otzaria', 'plugins'),
        baseUrl: 'https://otzaria.test',
        httpClient: site.build(),
      );

  List<String> warningsOf(List<PluginSyncProgress> events) => [
        for (final e in events)
          if (e.phase == PluginSyncPhase.warning) e.message,
      ];

  Future<PluginSyncOutcome> syncOutcome(
    _Site site, {
    List<PluginSyncProgress>? events,
    bool Function()? isCancelled,
    List<String> appVersions = const [],
  }) =>
      manager(site).sync(
        appVersions: appVersions,
        onProgress: events?.add,
        isCancelled: isCancelled,
      );

  Future<PluginCatalog> sync(
    _Site site, {
    List<PluginSyncProgress>? events,
    bool Function()? isCancelled,
    List<String> appVersions = const [],
  }) async =>
      (await syncOutcome(
        site,
        events: events,
        isCancelled: isCancelled,
        appVersions: appVersions,
      ))
          .catalog;

  group('תוספים שאינם עובדים בלי רשת', () {
    List<Map<String, dynamic>> catalog({bool? worksOffline}) {
      final plugins = _Site.defaultPlugins();
      plugins[1]['requiresNetwork'] = true;
      if (worksOffline != null) plugins[1]['worksOffline'] = worksOffline;
      return plugins;
    }

    Directory dirOf(String id) =>
        Directory(PluginMirrorStore(temp.path).pluginDir(id));

    test('אתר בלי worksOffline — לא מסונן ולא נמחק', () async {
      final result = await sync(_Site(plugins: catalog()));
      expect(result.plugins.map((p) => p.id), ['a', 'b']);
      expect(dirOf('b').existsSync(), isTrue);
    });

    test('worksOffline=true — יורד', () async {
      final result = await sync(_Site(plugins: catalog(worksOffline: true)));
      expect(result.plugins.map((p) => p.id), ['a', 'b']);
      expect(dirOf('b').existsSync(), isTrue);
    });

    test('worksOffline=false — לא יורד, ומה שכבר ירד נמחק', () async {
      await sync(_Site(plugins: catalog()));
      expect(dirOf('b').existsSync(), isTrue);

      final site = _Site(plugins: catalog(worksOffline: false));
      final peek = await manager(site).peekOnlineUpdates();
      expect(peek.hasUpdates, isTrue);
      expect(peek.newPlugins, isEmpty);

      final outcome = await syncOutcome(site);
      expect(outcome.catalog.plugins.map((p) => p.id), ['a']);
      expect(outcome.filteredOut, isEmpty);
      expect(dirOf('a').existsSync(), isTrue);
      expect(dirOf('b').existsSync(), isFalse);
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('בילד היסטורי שעובד בלי רשת נשאר כשהחי דורש רשת', () async {
      final initial = await sync(_Site(plugins: catalog()));
      final previous =
          initial.plugins.singleWhere((plugin) => plugin.id == 'b');
      final store = PluginMirrorStore(temp.path);
      final previousFile =
          File(store.absolutePath(previous.anyLocalFile!.relativePath));
      expect(previousFile.existsSync(), isTrue);

      final plugins = catalog(worksOffline: false);
      final b = plugins[1];
      b['versions'] = [
        {
          'version': b['version'],
          'requiresNetwork': true,
          'worksOffline': false,
          'isLatest': true,
          'downloadUrl': b['downloadUrl'],
        },
        {
          'version': '0.9.0',
          'requiresNetwork': true,
          'worksOffline': true,
          'downloadUrl': b['downloadUrl'],
        },
      ];
      final site = _Site(plugins: plugins);
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);
      final result = await sync(site);
      final historical =
          result.plugins.singleWhere((plugin) => plugin.id == 'b');
      expect(
          historical.versionEntries.map((entry) => entry.version), ['0.9.0']);
      expect(historical.localFileFor('0.9.0'), isNotNull);
      expect(previousFile.existsSync(), isFalse);
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('מזהה שמתנגש באותיות של תוסף פעיל אינו מוחק את קבציו', () async {
      await sync(_Site(plugins: catalog()));
      final plugins = catalog()
        ..add({'id': 'B', 'requiresNetwork': true, 'worksOffline': false});
      await sync(_Site(plugins: plugins));
      expect(dirOf('b').existsSync(), isTrue);
      expect(
          (await manager(_Site(plugins: plugins)).peekOnlineUpdates())
              .hasUpdates,
          isFalse);
    });

    test('כל התוספים דורשים רשת — אינו "קטלוג ריק"', () async {
      await sync(_Site(plugins: catalog()));
      final plugins = catalog(worksOffline: false).sublist(1);

      final result = await sync(_Site(plugins: plugins));

      expect(result.plugins, isEmpty);
      expect(dirOf('b').existsSync(), isFalse);
    });

    test('תיקייה שנשארה אחרי מחיקה — ההצצה עדיין מדווחת', () async {
      final site = _Site(plugins: catalog(worksOffline: false));
      await sync(site);
      dirOf('b').createSync(recursive: true);

      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);
      await sync(site);
      expect(dirOf('b').existsSync(), isFalse);
    });

    test('כל התוספים דורשים רשת: ההצצה ומסך הבחירה', () async {
      await sync(_Site(plugins: catalog()));
      final site = _Site(plugins: catalog(worksOffline: false).sublist(1));
      site.plugins.add({...site.plugins.single, 'id': 'a'});

      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);
      expect((await manager(site).fetchSelection()).plugins, isEmpty);
    });

    test('גם תיקיית מתקיני השירות נמחקת', () async {
      await sync(_Site(plugins: catalog()));
      final services = Directory(
        p.join(PluginMirrorStore(temp.path).pluginsDir, 'services', 'b'),
      )..createSync(recursive: true);

      await sync(_Site(plugins: catalog(worksOffline: false)));

      expect(services.existsSync(), isFalse);
    });

    test('מזהה "." אינו מוחק את כל התוספים', () async {
      await sync(_Site(plugins: catalog()));
      final plugins = catalog()
        ..add({'id': '.', 'requiresNetwork': true, 'worksOffline': false});

      await sync(_Site(plugins: plugins));

      expect(dirOf('a').existsSync(), isTrue);
      expect(dirOf('b').existsSync(), isTrue);
    });

    test('סנכרון שבוטל אינו מוחק, וההצצה ממשיכה לדווח', () async {
      await sync(_Site(plugins: catalog()));
      final site = _Site(plugins: catalog(worksOffline: false));

      await sync(site, isCancelled: () => true);

      expect(dirOf('b').existsSync(), isTrue);
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);
    });

    test('תוסף שאינו דורש רשת אינו מסונן גם עם worksOffline=false', () async {
      final plugins = _Site.defaultPlugins();
      plugins[1]['requiresNetwork'] = false;
      plugins[1]['worksOffline'] = false;

      final result = await sync(_Site(plugins: plugins));

      expect(result.plugins.map((p) => p.id), ['a', 'b']);
      expect(dirOf('b').existsSync(), isTrue);
    });

    for (final (name, overrides) in <(String, IOOverrides Function())>[
      (
        'ביצירת תיקיית תוסף',
        () => FailingMkdirOverrides(
              (path) => path.endsWith('${p.separator}a'),
              errno: Platform.isWindows ? 112 : 28,
            ),
      ),
      (
        'בשמירת הקטלוג',
        () => FailingDiskOverrides(
              (path) => path.contains('catalog.json.') && path.endsWith('.tmp'),
            ),
      ),
    ]) {
      test('כונן מלא $name — המראה הקיימת נשמרת', () async {
        await sync(_Site(plugins: catalog()));
        final site = _Site(plugins: catalog(worksOffline: false));
        site.plugins.first['version'] = '2.0.0';

        await IOOverrides.runWithIOOverrides(
          () => manager(site).sync().then<void>((_) {}, onError: (_) {}),
          overrides(),
        );

        expect(dirOf('b').existsSync(), isTrue);
      });
    }

    test(
      'קובץ נעול אינו מפיל את הסנכרון, וההצצה ממשיכה לדווח',
      () async {
        await sync(_Site(plugins: catalog()));
        final file = dirOf('b').listSync().whereType<File>().first;
        final handle = file.openSync();
        final site = _Site(plugins: catalog(worksOffline: false));
        try {
          final result = await sync(site);

          expect(result.plugins.map((p) => p.id), ['a']);
          expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);
        } finally {
          handle.closeSync();
        }
      },
      // רק ב-Windows קובץ פתוח חוסם מחיקה.
      testOn: 'windows',
    );
  });

  group('סנכרון מלא', () {
    for (final minimum in ['0.9.98', '0.9.98.2']) {
      test('#144: four downloads remain available (minimum $minimum)',
          () async {
        const apps = ['0.9.98', '0.9.98.2+807'];
        List<Map<String, dynamic>> catalog(String version) => [
              for (final id in ['a', 'b', 'c', 'd'])
                {
                  'id': id,
                  'name': id,
                  'version': version,
                  'supportsDirectInstall': true,
                  'versions': [
                    if (version != '1.0.0')
                      {
                        'version': version,
                        'compatibleWith': id == 'a' ? apps.first : minimum,
                        'downloadUrl': '/api/plugins/$id@$version/download',
                        'supportsDirectInstall': true,
                      },
                    {
                      'version': '1.0.0',
                      'compatibleWith': apps.first,
                      'downloadUrl': '/api/plugins/$id@1.0.0/download',
                      'supportsDirectInstall': true,
                    },
                  ],
                },
            ];

        await sync(_Site(plugins: catalog('1.0.0')), appVersions: apps);
        for (final id in ['a', 'b', 'c', 'd']) {
          File(p.join(temp.path, 'otzaria', 'plugins', 'installed',
              'manifest-$id', '.release-old', 'manifest.json'))
            ..createSync(recursive: true)
            ..writeAsStringSync('{"id":"manifest-$id","version":"1.0.0"}');
        }

        for (final version in ['2.0.0', '3.0.0']) {
          final site = _Site(plugins: catalog(version));
          final online = manager(site);
          final peek = await online.peekOnlineUpdates(appVersions: apps);
          expect(peek.newCount + peek.updatedCount + peek.missingCount, 4);
          final outcome = await online.sync(appVersions: apps);
          expect(outcome.fetched, 4);
          expect(outcome.provesMissingContent, isFalse);
          expect(site.requestsMatching('/download'), hasLength(4));

          final offlineSite = _Site()..failures['/api/plugins'] = 500;
          final offline = manager(offlineSite);
          final view = await offline.load();
          expect(offlineSite.requests, isEmpty);
          expect(view.installed, hasLength(4));
          for (final plugin in view.catalog.plugins) {
            expect(plugin.localFiles.keys, containsAll(['1.0.0', version]));
            expect(plugin.installTarget(apps.last)?.version, version);
            for (final build in plugin.localFiles.keys) {
              expect(
                  await PluginMirrorStore(temp.path).hasFileFor(plugin, build),
                  isTrue);
            }
          }
          List<String> updatesFor(String app) => [
                for (final plugin in view.catalog.plugins)
                  if (plugin.statusAgainst(view.installed, appVersion: app) ==
                      PluginInstallStatus.updateAvailable)
                    plugin.id,
              ];
          expect(updatesFor(apps.first),
              minimum == apps.first ? ['a', 'b', 'c', 'd'] : ['a']);
          expect(updatesFor(apps.last), ['a', 'b', 'c', 'd']);
          expect((await online.peekOnlineUpdates(appVersions: apps)).hasUpdates,
              isFalse);
        }
      });
    }

    test('#144: media changes do not require reinstalling plugin builds',
        () async {
      List<Map<String, dynamic>> catalog({bool changed = false}) => [
            for (final id in ['a', 'b', 'c', 'd'])
              {
                'id': id,
                'name': id,
                'version': changed && id == 'a' ? '2.0.0' : '1.0.0',
                'compatibleWith': '0.9.98',
                'downloadUrl': '/api/plugins/$id/download',
                'image': '/images/$id${changed ? '-new' : ''}',
              },
          ];
      await sync(_Site(plugins: catalog()));
      final site = _Site(plugins: catalog(changed: true));
      final peek = await manager(site).peekOnlineUpdates();
      expect(peek.newCount + peek.updatedCount + peek.missingCount, 4);
      final outcome = await syncOutcome(site);
      expect(outcome.fetched, 4);
      expect(outcome.provesMissingContent, isFalse);
      expect(site.requestsMatching('/download'), ['/api/plugins/a/download']);
      expect(
        [
          for (final plugin in outcome.catalog.plugins)
            if (plugin.statusAgainst({
                  for (final id in ['a', 'b', 'c', 'd'])
                    'manifest-$id': '1.0.0',
                }, appVersion: '0.9.98') ==
                PluginInstallStatus.updateAvailable)
              plugin.id,
        ],
        ['a'],
      );
    });

    test('מושך תוספים, קטגוריות וטקסטים של דף הבית', () async {
      final site = _Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'],
        ),
      );
      final catalog = await sync(site);

      expect(catalog.plugins.map((e) => e.id), ['a', 'b']);
      expect(catalog.home.title, 'חנות התוספים של אוצריא');
      expect(catalog.home.subtitle, 'תוספים שמרחיבים את הלימוד');
      expect(catalog.lastSync, isNotNull);

      final category = catalog.categories.single;
      expect(category.slug, 'study');
      // הסיכום (כולל שורת דף-הבית) מגיע מ-store-home...
      expect(category.showOnHome, isTrue);
      expect(category.homeLimit, 4);
      // ...והסדר הידני מדף הקטגוריה; מזהה שאינו בקטלוג יורד בשקט.
      expect(category.pluginIds, ['b', 'a']);

      final featured = catalog.plugins.first;
      expect(featured.isFeatured, isTrue);
      expect(featured.categorySlugs, ['study']);
      expect(featured.manifestId, 'manifest-a');
      expect(featured.imagePath, 'files/a/image.png');
      expect(featured.screenshotPaths, [
        'files/a/screenshot-0.png',
        'files/a/screenshot-1.png',
      ]);
      expect(featured.anyLocalFile?.fileName, 'plugin.otzplugin');
      expect(featured.anyLocalFile?.ext, '.otzplugin');
      expect(
        featured.remoteDownloadUrl,
        'https://otzaria.test/api/plugins/a/download',
      );
    });

    test('הקטלוג והקבצים נכתבים למראה ונקראים ממנה בלי רשת', () async {
      await sync(_Site());

      final store = PluginMirrorStore(temp.path);
      final catalog = await store.load();

      expect(catalog.plugins.length, 2);
      // שם הקובץ נושא את הגרסה — שני בילדים של אותו תוסף שוכנים זה לצד זה.
      expect(
        File(store.absolutePath('files/a/plugin-1.0.0.otzplugin')).existsSync(),
        isTrue,
      );
      expect(File(store.catalogPath).existsSync(), isTrue);
    });

    test('כל מה שהסנכרון כותב יושב תחת PluginsManager.mirrorDirsIn', () async {
      await sync(
        _Site(
          plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
        ),
      );

      final roots = PluginsManager.mirrorDirsIn(temp.path);
      final written = temp
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path)
          .toList();

      expect(written, isNotEmpty);
      for (final path in written) {
        expect(
          roots.any((root) => p.isWithin(root, path)),
          isTrue,
          reason: path,
        );
      }
    });

    test('תוסף שאין לו downloadUrl אינו מוריד כלום ונשאר בקטלוג', () async {
      final site = _Site(
        plugins: [
          {'id': 'c', 'name': 'גימל', 'version': '1.0.0'},
        ],
      );
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.plugins.single.id, 'c');
      expect(catalog.plugins.single.localFiles, isEmpty);
      expect(site.requestsMatching('/download'), isEmpty);
      expect(warningsOf(events), isEmpty);
    });
  });

  group('כשל במבנה החנות אינו מפיל את הסנכרון', () {
    test('store-home שנופל משאיר את הקטגוריות והטקסטים שכבר במראה', () async {
      await sync(_Site());

      final site = _Site()..failures['/api/plugins/store-home'] = 404;
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.categories.single.pluginIds, ['b', 'a']);
      expect(catalog.categories.single.name, 'כלי לימוד');
      expect(catalog.home.title, 'חנות התוספים של אוצריא');
      expect(catalog.plugins.first.categorySlugs, ['study']);
      expect(catalog.plugins.length, 2);
      expect(
        warningsOf(events).single,
        strings.syncStructureFailed(
          strings.loadFailed(strings.whatStoreStructure, 404),
        ),
      );
      // בלי דף הבית אין את מי לשאול על חברות בקטגוריה.
      expect(
        site.requests.where((r) => r.startsWith('/api/plugins/categories')),
        isEmpty,
      );
    });

    test(
      'store-home שנופל בסנכרון ראשון מסתיים בלי קטגוריות ובלי חריג',
      () async {
        final site = _Site()..failures['/api/plugins/store-home'] = 500;
        final events = <PluginSyncProgress>[];
        final catalog = await sync(site, events: events);

        expect(catalog.plugins.length, 2);
        expect(catalog.categories, isEmpty);
        expect(catalog.home, PluginStoreHome.empty);
        expect(warningsOf(events), hasLength(1));
        expect(events.last.phase, PluginSyncPhase.done);
      },
    );

    test('כל תוסף שירד מדווח את הבתים שירדו לו ואת משך ההורדה', () async {
      final events = <PluginSyncProgress>[];
      final site = _Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/s0', '/api/plugins/a/s1'],
        ),
      );
      final catalog = await sync(site, events: events);

      final finished = {
        for (final e in events)
          if (e.phase == PluginSyncPhase.pluginFinished) e.message: e,
      };
      int buildSize(String id) => catalog.plugins
          .firstWhere((x) => x.id == id)
          .localFiles
          .values
          .single
          .size;
      const pngSize = 8;
      expect(finished.keys, unorderedEquals(['אלף', 'בית']));
      expect(finished['אלף']!.bytes, buildSize('a') + 3 * pngSize);
      expect(finished['בית']!.bytes, buildSize('b'));
      expect(finished.values.every((e) => e.elapsed != null), isTrue);
      expect(finished.values.every((e) => e.fraction == null), isTrue);

      final again = <PluginSyncProgress>[];
      await sync(site, events: again);
      expect(
        again.where((e) => e.phase == PluginSyncPhase.pluginFinished),
        isEmpty,
      );
    });

    test('סנכרון שבוטל באמצע אינו מדווח זמנים של תוספים חלקיים', () async {
      final events = <PluginSyncProgress>[];
      var cancelled = false;
      await manager(_Site()).sync(
        onProgress: (e) {
          events.add(e);
          if (e.phase == PluginSyncPhase.plugin) cancelled = true;
        },
        isCancelled: () => cancelled,
      );
      expect(
        events.where((e) => e.phase == PluginSyncPhase.pluginFinished),
        isEmpty,
      );
    });

    for (final acceptsRange in [true, false]) {
      test('המשך הורדה מודד רק תעבורה חדשה (Range=$acceptsRange)', () async {
        final bytes = pluginBytes('{"id":"manifest-a","version":"1.0.0"}');
        final prefix = bytes.length * 3 ~/ 4;
        final store = PluginMirrorStore(temp.path);
        final staging = '${store.pluginFilePathNoExt('a', '1.0.0')}.download';
        final part = File('$staging.part');
        await part.parent.create(recursive: true);
        await part.writeAsBytes(bytes.sublist(0, prefix));
        await File('$staging.resume').writeAsString(jsonEncode({
          'url': 'https://otzaria.test/api/plugins/a/download',
          'expectedSize': null,
          'etag': '"v1"',
          'total': bytes.length,
          'headers': <String, String>{},
        }));
        final site = _Site(plugins: [
          {
            'id': 'a',
            'name': 'אלף',
            'version': '1.0.0',
            'downloadUrl': '/api/plugins/a/download',
          },
        ]);
        final fallback = site.build();
        addTearDown(fallback.close);
        final transport = MockClient((request) async {
          if (!request.url.path.endsWith('/download')) {
            return fallback.get(request.url);
          }
          expect(request.headers['Range'], 'bytes=$prefix-');
          return http.Response.bytes(
            acceptsRange ? bytes.sublist(prefix) : bytes,
            acceptsRange ? 206 : 200,
            headers: {
              if (acceptsRange)
                'content-range':
                    'bytes $prefix-${bytes.length - 1}/${bytes.length}',
            },
          );
        });
        final client = PluginStoreClient(
          baseUrl: 'https://otzaria.test',
          client: transport,
        );
        addTearDown(client.dispose);
        final events = <PluginSyncProgress>[];
        final outcome = await PluginMirrorSync(client: client, store: store)
            .sync(onProgress: events.add);

        expect(outcome.failed, isEmpty);
        final finished = events.singleWhere(
          (event) => event.phase == PluginSyncPhase.pluginFinished,
        );
        expect(finished.bytes,
            acceptsRange ? bytes.length - prefix : bytes.length);
        final build = outcome.catalog.plugins.single.localFiles.values.single;
        expect(build.size, bytes.length);
        expect(await File(store.absolutePath(build.relativePath)).readAsBytes(),
            bytes);
      });
    }

    test('גם מדיה שנדחתה אחרי ההורדה נכללת בתעבורה שנמדדה', () async {
      final site = _Site()
        ..bodies['/api/plugins/a/image'] = utf8.encode('<html>blocked</html>');
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(site, events: events);

      expect(outcome.incompleteMedia, ['אלף']);
      expect(outcome.pendingPlugins.values, contains('אלף'));
      final finished = events.singleWhere((event) =>
          event.phase == PluginSyncPhase.pluginFinished &&
          event.message == 'אלף');
      final build = outcome.catalog.plugins
          .firstWhere((plugin) => plugin.id == 'a')
          .localFiles
          .values
          .single;
      expect(finished.bytes,
          build.size + site.bodies['/api/plugins/a/image']!.length);
    });

    test('דף קטגוריה שנופל שומר את החברות הקודמת מהמראה', () async {
      await sync(_Site());

      final site = _Site()..failures['/api/plugins/categories/study'] = 500;
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.categories.single.pluginIds, ['b', 'a']);
      expect(
        warningsOf(events).single,
        strings.syncCategoryFailed(
          'כלי לימוד',
          strings.loadFailed(strings.whatCategory('study'), 500),
        ),
      );
    });

    test('דף קטגוריה שנופל בסנכרון ראשון נופל לסיכום של דף הבית', () async {
      final site = _Site()..failures['/api/plugins/categories/study'] = 404;
      final catalog = await sync(site);

      // דף הבית החזיר רק את a — פחות מהחברות המלאה, אבל לא ריק.
      expect(catalog.categories.single.pluginIds, ['a']);
      expect(catalog.plugins.first.categorySlugs, ['study']);
      expect(catalog.plugins.last.categorySlugs, isEmpty);
    });

    test('קטגוריה בלי slug בדף הבית מדולגת', () async {
      final site = _Site()
        ..storeHome = {
          'settings': const {'homeTitle': 'החנות'},
          'categories': [
            {'name': 'בלי slug'},
            'זבל',
          ],
        };
      final catalog = await sync(site);

      expect(catalog.categories, isEmpty);
      expect(catalog.home.title, 'החנות');
    });
  });

  group('כשל ברשימת התוספים עצמה כן עוצר', () {
    test('סטטוס שגיאה ב-/api/plugins זורק ואינו נוגע בקטלוג הקיים', () async {
      await sync(_Site());
      final before =
          File(PluginMirrorStore(temp.path).catalogPath).readAsStringSync();

      final site = _Site()..failures['/api/plugins'] = 503;

      await expectLater(
        sync(site),
        throwsA(
          isA<PluginStoreException>().having(
            (e) => e.message,
            'message',
            strings.loadFailed(strings.whatPluginList, 503),
          ),
        ),
      );
      expect(
        File(PluginMirrorStore(temp.path).catalogPath).readAsStringSync(),
        before,
      );
    });

    test('תשובה שאינה רשימה זורקת', () async {
      final broken = MockClient((_) async => jsonResponse({'plugins': []}));
      final manager = PluginsManager(
        resolveMirrorDir: () async => temp.path,
        baseUrl: 'https://otzaria.test',
        httpClient: broken,
      );

      await expectLater(
        manager.sync(),
        throwsA(
          isA<PluginStoreException>().having(
            (e) => e.message,
            'message',
            strings.responseNotPluginList,
          ),
        ),
      );
    });
  });

  group('כשל בנכס בודד', () {
    test('תמונה שנכשלה מדווחת כאזהרה והתוסף נשאר', () async {
      final site = _Site()..failures['/api/plugins/a/image'] = 404;
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.plugins.length, 2);
      expect(catalog.plugins.first.imagePath, isNull);
      expect(
        warningsOf(events).single,
        strings.syncImageFailed(
          'אלף',
          strings.httpStatusFor(404, '/api/plugins/a/image'),
        ),
      );
    });

    test('דף חסימה במקום תמונה אינו נשמר כתמונה, והקודמת נשארת', () async {
      await sync(_Site());
      final image =
          File(p.join(temp.path, 'plugins', 'files', 'a', 'image.png'));
      final before = image.readAsBytesSync();

      final blocked = _Site()
        ..plugins.first['image'] = '/api/plugins/a/image-v2'
        ..bodies['/api/plugins/a/image-v2'] =
            utf8.encode('<!doctype html><html>חסום</html>');
      final events = <PluginSyncProgress>[];
      final catalog = await sync(blocked, events: events);

      expect(catalog.plugins.first.imagePath, 'files/a/image.png');
      expect(image.readAsBytesSync(), before);
      expect(
        warningsOf(events).single,
        strings.syncImageFailed('אלף', strings.downloadedFileNotImage),
      );
      final again = _Site()..plugins.first['image'] = '/api/plugins/a/image-v2';
      await sync(again);
      expect(again.requestsMatching('image-v2'), hasLength(1));
    });

    test('צילום מסך אחד שנכשל אינו מוחק את השאר', () async {
      final site = _Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'],
        ),
      )..failures['/api/plugins/a/shot-1'] = 500;
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.plugins.first.screenshotPaths, [
        'files/a/screenshot-0.png',
      ]);
      expect(
        warningsOf(events).single,
        strings.syncScreenshotFailed(
          'אלף',
          strings.httpStatusFor(500, '/api/plugins/a/shot-1'),
        ),
      );
    });

    test(
        'כשל מדיה בלבד כשהבילד קיים: אינו כשל התקנה, אבל הסנכרון מסומן לא '
        'שלם בהתאם להצצה', () async {
      final site = _Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'],
        ),
      )..failures['/api/plugins/a/shot-1'] = 500;
      final outcome = await syncOutcome(site);

      expect(outcome.catalog.plugins.first.localFiles, isNotEmpty);
      expect(outcome.hasFailures, isFalse);
      expect(outcome.incompleteMedia, ['אלף']);
      expect(outcome.hasIncompleteSync, isTrue);
      expect(outcome.hasStorageFailure, isFalse);
      expect((await manager(site).peekOnlineUpdates()).hasUpdates, isTrue);

      final clean = await syncOutcome(_Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'],
        ),
      ));
      expect(clean.incompleteMedia, isEmpty);
      expect(clean.hasIncompleteSync, isFalse);
    });

    test('קובץ תוסף שלא ירד — התוסף נשאר במצב unknown, וזה תקין', () async {
      final site = _Site()..failures['/api/plugins/a/download'] = 500;
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      final plugin = catalog.plugins.first;
      expect(plugin.localFiles, isEmpty);
      expect(plugin.manifestId, isNull);
      // בלי הקובץ אין manifestId, ולכן אין מול מה להשוות — לא שגיאה.
      expect(
        plugin.statusAgainst({'manifest-a': '1.0.0'}),
        PluginInstallStatus.unknown,
      );
      expect(
        warningsOf(events).single,
        strings.syncPluginFileFailed(
          'אלף',
          // הכתובת המלאה כפי שנשמרה בקטלוג — ממנה מנסים להוריד.
          strings.httpStatusFor(
            500,
            'https://otzaria.test/api/plugins/a/download',
          ),
        ),
      );
      expect(events.last.phase, PluginSyncPhase.done);
    });

    test('כשל בזמן קצוב מדווח בעברית, ולא כ-TimeoutException גולמי', () async {
      final site = _Site()..stalls.add('/api/plugins/a/download');
      final events = <PluginSyncProgress>[];

      await (manager(site)..networkTimeout = const Duration(milliseconds: 20))
          .sync(onProgress: events.add);

      expect(
        warningsOf(events).single,
        strings.syncPluginFileFailed('אלף', strings.networkTimedOut),
      );
    });
  });

  group('תשובה ריקה אינה מרוקנת מראה קיימת', () {
    test('רשימת תוספים ריקה מול קטלוג קיים — נזרק, והמראה נשארת', () async {
      await sync(_Site());

      await expectLater(sync(_Site(plugins: [])), throwsA(isA<StateError>()));
      final onDisk = await PluginMirrorStore(temp.path).load();
      expect(onDisk.plugins.map((e) => e.id), ['a', 'b']);
      expect(onDisk.categories, isNotEmpty);
    });

    test('רשימה ריקה בסנכרון ראשון תקינה — אין מה לאבד', () async {
      final catalog = await sync(_Site(plugins: []));
      expect(catalog.plugins, isEmpty);
    });

    test('דף בית בלי קטגוריות אינו מוחק את אלה שכבר במראה', () async {
      await sync(_Site());

      final site = _Site()..storeHome = {'settings': {}, 'categories': []};
      final events = <PluginSyncProgress>[];
      final catalog = await sync(site, events: events);

      expect(catalog.categories, hasLength(1));
      expect(catalog.categories.single.slug, 'study');
      expect(catalog.home.title, 'חנות התוספים של אוצריא');
      expect(
        warningsOf(events),
        contains(strings.syncStructureFailed(strings.syncStructureEmpty)),
      );
    });
  });

  group('סיומת קובץ הבילד', () {
    test('בילד שהאתר שולח בשם .zip נשמר כ-.otzplugin', () async {
      final catalog = await sync(_Site()..downloadFileName = 'plugin.zip');

      final file = catalog.plugins.first.localFileFor('1.0.0')!;
      expect(file.relativePath, 'files/a/plugin-1.0.0.otzplugin');
      expect(file.ext, '.otzplugin');
      expect(file.fileName, 'plugin.otzplugin');
      final store = PluginMirrorStore(temp.path);
      expect(await store.hasFileFor(catalog.plugins.first, '1.0.0'), isTrue);
    });

    test('רשומה ישנה של בילד .zip יורדת מחדש כ-.otzplugin', () async {
      await sync(_Site());
      final store = PluginMirrorStore(temp.path);
      final old = await store.load();
      final zipPath = store.absolutePath('files/a/plugin-1.0.0.zip');
      File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'))
          .renameSync(zipPath);
      await store.save(
        PluginCatalog(
          lastSync: old.lastSync,
          categories: old.categories,
          home: old.home,
          plugins: [
            for (final plugin in old.plugins)
              plugin.id == 'a'
                  ? plugin.copyWith(
                      localFiles: {
                        '1.0.0': PluginLocalFile(
                          relativePath: 'files/a/plugin-1.0.0.zip',
                          fileName: 'plugin.zip',
                          ext: '.zip',
                          size: File(zipPath).lengthSync(),
                          sourceUrl:
                              'https://otzaria.test/api/plugins/a/download',
                        ),
                      },
                    )
                  : plugin,
          ],
        ),
      );

      final second = _Site();
      final catalog = await sync(second);

      expect(second.requestsMatching('/a/download'), hasLength(1));
      expect(
        catalog.plugins.first.localFileFor('1.0.0')!.relativePath,
        'files/a/plugin-1.0.0.otzplugin',
      );
      expect(File(zipPath).existsSync(), isFalse);
    });
  });

  group('דילוג על הורדה חוזרת', () {
    test('שום דבר לא השתנה — לא הקובץ, לא התמונה ולא צילומי המסך', () async {
      final shots = ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'];
      await sync(_Site(plugins: _Site.defaultPlugins(screenshots: shots)));

      final second = _Site(plugins: _Site.defaultPlugins(screenshots: shots));
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(second, events: events);
      final catalog = outcome.catalog;

      expect(second.requestsMatching('/download'), isEmpty);
      expect(second.requestsMatching('/image'), isEmpty);
      expect(second.requests.where((r) => r.contains('shot-')), isEmpty);
      // הנתיבים שכבר במראה נשארים בקטלוג, אחרת הדילוג היה מוחק אותם.
      expect(catalog.plugins.first.imagePath, 'files/a/image.png');
      expect(catalog.plugins.first.screenshotPaths, hasLength(2));
      // ולא רק שלא ירד כלום — התוספים האלה לא נכנסו לסבב בכלל.
      expect(outcome.fetched, 0);
      expect(outcome.skipped, 2);
      expect(
        events.where(
          (e) => e.phase == PluginSyncPhase.plugin && e.current != null,
        ),
        isEmpty,
      );
    });

    test('קטלוג ישן בלי כתובות הנכסים אינו מוריד את התמונות מחדש', () async {
      final shots = ['/api/plugins/a/shot-0'];
      await sync(_Site(plugins: _Site.defaultPlugins(screenshots: shots)));

      // מדמה קטלוג שנכתב לפני שכתובות הנכסים נכנסו אליו.
      final store = PluginMirrorStore(temp.path);
      final old = await store.load();
      await store.save(
        PluginCatalog(
          lastSync: old.lastSync,
          categories: old.categories,
          home: old.home,
          plugins: [
            for (final plugin in old.plugins)
              StorePlugin.fromJson(
                plugin.toJson()
                  ..remove('remoteImageUrl')
                  ..remove('remoteScreenshotUrls'),
              ),
          ],
        ),
      );

      final second = _Site(plugins: _Site.defaultPlugins(screenshots: shots));
      final outcome = await syncOutcome(second);

      // הכתובות נכתבות לקטלוג גם בלי הורדה, ולכן ההגירה נסגרת מעצמה.
      expect(second.requestsMatching('/image'), isEmpty);
      expect(second.requests.where((r) => r.contains('shot-')), isEmpty);
      expect(outcome.fetched, 0);
      expect(outcome.cancelled, isFalse);
      expect(
        outcome.catalog.plugins.first.remoteImageUrl,
        '/api/plugins/a/image',
      );
    });

    test('המונה סופר רק את מי שיש בו מה להוריד, לא את כל החנות', () async {
      await sync(_Site());

      // רק a התעדכן; b כבר במראה ולא אמור להיספר.
      final second = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'));
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(second, events: events);

      expect(outcome.fetched, 1);
      expect(outcome.skipped, 1);
      expect(outcome.failed, isEmpty);
      final counted = [
        for (final e in events)
          if (e.phase == PluginSyncPhase.plugin && e.current != null) e,
      ];
      expect(counted.single.message, strings.syncPlugin('אלף', 1, 1));
      expect(events.last.message, strings.syncDoneCounts(1, 1));
    });

    test('קובץ שנכשל נספר ככישלון — המראה עדיין חסרה אותו', () async {
      final site = _Site()..failures['/api/plugins/a/download'] = 500;
      final outcome = await syncOutcome(site);

      expect(outcome.failed, ['אלף']);
      expect(outcome.hasFailures, isTrue);
    });

    test('תמונה שהוחלפה באתר יורדת מחדש — לבדה', () async {
      await sync(_Site());

      final second = _Site()
        ..plugins.first['image'] = '/api/plugins/a/image-v2';
      final catalog = await sync(second);

      expect(second.requestsMatching('image-v2'), hasLength(1));
      expect(second.requestsMatching('/download'), isEmpty);
      // שם הקובץ במראה קבוע; מה שהשתנה הוא רק המקור שממנו הוא נמשך.
      expect(catalog.plugins.first.imagePath, 'files/a/image.png');
    });

    // האתר מקדם את `updatedAt` של כל התוספים מדי יום — כל החנות ירדה מחדש.
    test('updatedAt שהשתנה לבדו אינו מוריד תמונות', () async {
      await sync(
        _Site(
          plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
        )..plugins.first['updatedAt'] = '2026-10-08',
      );

      final second = _Site(
        plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
      )..plugins.first['updatedAt'] = '2026-10-09';
      expect((await manager(second).peekOnlineUpdates()).hasUpdates, isFalse);
      final outcome = await syncOutcome(second);

      expect(second.requestsMatching('/image'), isEmpty);
      expect(second.requestsMatching('shot-'), isEmpty);
      expect(outcome.fetched, 0);
    });

    test('גרסה שהשתנתה מורידה את התמונה מחדש מאותה כתובת', () async {
      await sync(_Site());

      final second = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'));
      await sync(second);

      expect(second.requestsMatching('/image'), hasLength(1));
    });

    test('קטלוג בלי mediaVersion אינו מוריד תמונות, ונרשמת הגרסה', () async {
      await sync(_Site());
      await _dropMediaVersion(temp.path);

      final second = _Site()..plugins.first['updatedAt'] = 'new';
      final catalog = await sync(second);

      expect(second.requestsMatching('/image'), isEmpty);
      expect(catalog.plugins.first.mediaVersion, '1.0.0');
    });

    test('קטלוג בלי mediaVersion: גרסה חדשה שתמונתה נכשלה מנסה שוב', () async {
      await sync(_Site());
      await _dropMediaVersion(temp.path);

      final failing = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'))
        ..failures['/api/plugins/a/image'] = 500;
      await sync(failing);

      final retry = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'));
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isTrue);
      await sync(retry);
      expect(retry.requestsMatching('/image'), hasLength(1));
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('תמונה שנמחקה מהמראה יורדת שוב', () async {
      await sync(_Site());
      File(PluginMirrorStore(temp.path).absolutePath('files/a/image.png'))
          .deleteSync();

      final second = _Site();
      await sync(second);

      expect(second.requestsMatching('/image'), hasLength(1));
    });

    test('צילום מסך שנוסף מוריד את כל הסדרה, כי השמות לפי אינדקס', () async {
      await sync(
        _Site(
          plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
        ),
      );

      final second = _Site(
        plugins: _Site.defaultPlugins(
          screenshots: ['/api/plugins/a/shot-new', '/api/plugins/a/shot-0'],
        ),
      );
      final catalog = await sync(second);

      expect(second.requests.where((r) => r.contains('shot-')), hasLength(2));
      expect(catalog.plugins.first.screenshotPaths, [
        'files/a/screenshot-0.png',
        'files/a/screenshot-1.png',
      ]);
    });

    test('כתובת הורדה שהשתנתה מורידה מחדש גם באותה גרסה', () async {
      await sync(_Site());

      final second = _Site()
        ..plugins.first['downloadUrl'] = '/api/plugins/a/download?v=2';
      await sync(second);

      expect(second.requestsMatching('/download'), hasLength(1));
    });

    for (final legacy in [false, true]) {
      test('כשל בהחלפת כתובת באותה גרסה מנסה שוב: קטלוג ישן $legacy', () async {
        await sync(_Site());
        if (legacy) {
          final store = PluginMirrorStore(temp.path);
          final old = await store.load();
          final json = old.toJson();
          for (final plugin in json['plugins'] as List) {
            for (final file in (plugin['localFiles'] as Map).values) {
              (file as Map).remove('sourceUrl');
            }
          }
          await store.save(PluginCatalog.fromJson(json));
        }
        final failing = _Site()
          ..plugins.first['downloadUrl'] = '/api/plugins/a/download?v=2'
          ..failures['/api/plugins/a/download'] = 500;
        await sync(failing);

        final retry = _Site()
          ..plugins.first['downloadUrl'] = '/api/plugins/a/download?v=2';
        final pending = await manager(retry).peekOnlineUpdates();
        expect(pending.hasUpdates, isTrue);
        await sync(retry);
        expect(retry.requestsMatching('/download'), [
          '/api/plugins/a/download',
        ]);

        final unchanged = _Site()
          ..plugins.first['downloadUrl'] = '/api/plugins/a/download?v=2';
        await sync(unchanged);
        expect(unchanged.requestsMatching('/download'), isEmpty);
      });
    }

    test('הורדה שנכשלה — הבילד שבמראה נשמר, והחדש יורד בסבב הבא', () async {
      await sync(_Site());

      // גרסה חדשה באתר, אבל ההורדה נופלת. הקטלוג חייב להמשיך להצביע על
      // הקובץ של 1.0.0 (עדיף בילד ישן שרץ מכלום), ו**לא** לרשום את 1.1.0 —
      // אחרת בדיקת ה-unchanged תתאים לנצח והקובץ החדש לא יירד לעולם.
      final failing = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'))
        ..failures['/api/plugins/a/download'] = 500;
      final afterFailure = await sync(failing);
      expect(afterFailure.plugins.first.localFiles.keys, ['1.0.0']);

      final retry = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'));
      final catalog = await sync(retry);
      expect(retry.requestsMatching('/download'), ['/api/plugins/a/download']);
      expect(catalog.plugins.first.localFiles.keys, ['1.1.0']);
    });

    for (final changedUrl in [false, true]) {
      test('תמונה שהתחדשה ולא ירדה מנסה שוב: כתובת חדשה $changedUrl', () async {
        final original = _Site();
        await sync(original);
        final failing = _Site()
          ..plugins.first['version'] = changedUrl ? '1.0.0' : '1.1.0'
          ..plugins.first['image'] =
              changedUrl ? '/api/plugins/a/new-image' : '/api/plugins/a/image';
        failing.failures[failing.plugins.first['image'] as String] = 500;
        final afterFailure = await sync(failing);
        expect(afterFailure.plugins.first.imagePath, 'files/a/image.png');

        final retry = _Site(plugins: failing.plugins);
        expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isTrue);
        await sync(retry);
        expect(
          retry.requests,
          contains(failing.plugins.first['image'] as String),
        );
        expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isFalse);
      });
    }

    test('סדרת צילומים שהתחדשה ונכשלה כולה מנסה שוב', () async {
      final original = _Site(
        plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
      );
      await sync(original);
      final failing = _Site(plugins: original.plugins)
        ..plugins.first['version'] = '1.1.0'
        ..failures['/api/plugins/a/shot-0'] = 500;
      await sync(failing);

      final retry = _Site(plugins: failing.plugins);
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isTrue);
      await sync(retry);
      expect(retry.requests, contains('/api/plugins/a/shot-0'));
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('צילום מסך שנכשל אינו מוריד שוב את התמונה בסבב הבא', () async {
      const shots = ['/api/plugins/a/shot-0', '/api/plugins/a/shot-1'];
      await sync(_Site(plugins: _Site.defaultPlugins(screenshots: shots)));

      final failing = _Site(
        plugins: _Site.defaultPlugins(versionA: '1.1.0', screenshots: shots),
      )..failures['/api/plugins/a/shot-1'] = 500;
      await sync(failing);
      expect(failing.requestsMatching('/image'), hasLength(1));

      final retry = _Site(
        plugins: _Site.defaultPlugins(versionA: '1.1.0', screenshots: shots),
      );
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isTrue);
      await sync(retry);
      expect(retry.requestsMatching('/image'), isEmpty);
      expect(retry.requests.where((r) => r.contains('shot-')), hasLength(2));
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('תמונה שנכשלה אינה מורידה שוב את צילומי המסך בסבב הבא', () async {
      const shots = ['/api/plugins/a/shot-0'];
      await sync(_Site(plugins: _Site.defaultPlugins(screenshots: shots)));

      final failing = _Site(
        plugins: _Site.defaultPlugins(versionA: '1.1.0', screenshots: shots),
      )..failures['/api/plugins/a/image'] = 500;
      await sync(failing);
      expect(failing.requestsMatching('shot-0'), hasLength(1));

      final retry = _Site(
        plugins: _Site.defaultPlugins(versionA: '1.1.0', screenshots: shots),
      );
      await sync(retry);
      expect(retry.requestsMatching('/image'), hasLength(1));
      expect(retry.requests.where((r) => r.contains('shot-')), isEmpty);
      expect((await manager(retry).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('תמונה וצילומי מסך שהוסרו באתר יוצאים מהקטלוג', () async {
      await sync(
        _Site(
          plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
        ),
      );

      final removed = _Site()..plugins.first['image'] = '';
      expect((await manager(removed).peekOnlineUpdates()).hasUpdates, isTrue);
      final catalog = await sync(removed);

      expect(catalog.plugins.first.imagePath, isNull);
      expect(catalog.plugins.first.screenshotPaths, isEmpty);
      expect(removed.requestsMatching('/image'), isEmpty);
      expect(removed.requests.where((r) => r.contains('shot-')), isEmpty);
      expect((await manager(removed).peekOnlineUpdates()).hasUpdates, isFalse);

      final restored = _Site();
      final again = await sync(restored);
      expect(restored.requestsMatching('/image'), hasLength(1));
      expect(again.plugins.first.imagePath, 'files/a/image.png');
    });

    test('צילומי מסך שהוסרו באתר מדווחים בהצצה ויוצאים מהקטלוג', () async {
      await sync(
        _Site(
          plugins: _Site.defaultPlugins(screenshots: ['/api/plugins/a/shot-0']),
        ),
      );

      final removed = _Site();
      expect((await manager(removed).peekOnlineUpdates()).hasUpdates, isTrue);
      final catalog = await sync(removed);

      expect(catalog.plugins.first.imagePath, 'files/a/image.png');
      expect(catalog.plugins.first.screenshotPaths, isEmpty);
      expect(removed.requestsMatching('/image'), isEmpty);
      expect((await manager(removed).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    test('גרסה שהשתנתה מורידה מחדש', () async {
      await sync(_Site());

      final second = _Site(plugins: _Site.defaultPlugins(versionA: '1.1.0'));
      final catalog = await sync(second);

      expect(second.requestsMatching('/download'), ['/api/plugins/a/download']);
      expect(catalog.plugins.first.version, '1.1.0');
      expect(catalog.plugins.first.manifestId, 'manifest-a');
    });

    test('manifestId חסר מקטלוג ישן מחולץ מהקובץ הקיים בלי הורדה', () async {
      await sync(_Site());

      // מדמה קטלוג שנכתב לפני שה-manifestId נכנס אליו.
      final store = PluginMirrorStore(temp.path);
      final old = await store.load();
      await store.save(
        PluginCatalog(
          lastSync: old.lastSync,
          categories: old.categories,
          home: old.home,
          plugins: [
            for (final plugin in old.plugins)
              StorePlugin.fromJson(plugin.toJson()..remove('manifestId')),
          ],
        ),
      );
      expect((await store.load()).plugins.first.manifestId, isNull);

      final second = _Site();
      final catalog = await sync(second);

      expect(catalog.plugins.first.manifestId, 'manifest-a');
      expect(second.requestsMatching('/download'), isEmpty);
    });

    test('חילוץ manifestId מקובץ קיים אינו נספר ואינו מדווח כהורדה', () async {
      await sync(_Site());

      // קטלוג ישן בלי manifestId — ל**כל** החנות יש עבודה, אבל היא מקומית.
      final store = PluginMirrorStore(temp.path);
      final old = await store.load();
      await store.save(
        PluginCatalog(
          lastSync: old.lastSync,
          categories: old.categories,
          home: old.home,
          plugins: [
            for (final plugin in old.plugins)
              StorePlugin.fromJson(plugin.toJson()..remove('manifestId')),
          ],
        ),
      );

      final second = _Site();
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(second, events: events);

      expect(second.requestsMatching('/download'), isEmpty);
      expect(outcome.fetched, 0);
      expect(outcome.skipped, 2);
      expect(
        events.where(
          (e) => e.phase == PluginSyncPhase.plugin && e.current != null,
        ),
        isEmpty,
      );
      // ועדיין — העבודה המקומית עצמה נעשתה.
      expect(outcome.catalog.plugins.first.manifestId, 'manifest-a');
    });
  });

  group('קובץ בילד פגום', () {
    test('דף HTML שחזר ב-200 אינו נרשם, ויורד שוב בסנכרון הבא', () async {
      final site = _Site()
        ..bodies['/api/plugins/a/download'] = utf8.encode(
          '<html>maintenance</html>',
        );
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(site, events: events);

      expect(outcome.catalog.plugins.first.localFiles, isEmpty);
      expect(outcome.failed, ['אלף']);
      final warning = warningsOf(events).single;
      expect(warning, contains('אלף'));
      expect(warning, contains(strings.downloadedFileNotPlugin));
      expect(warning, contains('size=24'));
      expect(warning, contains('head=3c68746d6c3e6d61'));
      final store = PluginMirrorStore(temp.path);
      expect(
        File(store.absolutePath('files/a/plugin-1.0.0.otzplugin')).existsSync(),
        isFalse,
      );

      final retry = _Site();
      final catalog = await sync(retry);
      expect(retry.requestsMatching('/download'), ['/api/plugins/a/download']);
      expect(catalog.plugins.first.localFiles.keys, ['1.0.0']);
      expect(catalog.plugins.first.manifestId, 'manifest-a');
    });

    test('HTML במקום בילד שכבר במראה אינו דורס את הקובץ הקיים', () async {
      await sync(_Site());
      final store = PluginMirrorStore(temp.path);
      final file = File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'));
      final original = file.readAsBytesSync();

      final failing = _Site()
        ..plugins.first['downloadUrl'] = '/api/plugins/a/download?v=2'
        ..bodies['/api/plugins/a/download'] = utf8.encode('<html></html>');
      final catalog = await sync(failing);

      expect(file.readAsBytesSync(), original);
      expect(catalog.plugins.first.localFiles.keys, ['1.0.0']);
    });

    test('בילד קטוע על הכונן יורד שוב, וההצצה מדווחת עליו כחסר', () async {
      await sync(_Site());
      final store = PluginMirrorStore(temp.path);
      final file = File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'));
      final bytes = file.readAsBytesSync();
      file.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));

      final second = _Site();
      final status = await manager(second).peekOnlineUpdates();
      expect(status.missingPlugins, ['אלף']);
      await sync(second);

      expect(second.requestsMatching('/download'), ['/api/plugins/a/download']);
      expect(file.readAsBytesSync(), bytes);
      expect((await manager(_Site()).peekOnlineUpdates()).hasUpdates, isFalse);
    });

    List<Map<String, dynamic>> sized(int size) => [
          {
            'id': 'a',
            'name': 'אלף',
            'version': '1.0.0',
            'downloadUrl': '/api/plugins/a/download',
            'versions': [
              {
                'version': '1.0.0',
                'downloadUrl': '/api/plugins/a/download',
                'pluginFileSize': size,
                'isLatest': true,
              },
            ],
          },
        ];

    test('הגודל שהאתר מצהיר עליו קובע אם הבילד שבמראה תקין', () async {
      await sync(_Site(plugins: sized(0)));
      final store = PluginMirrorStore(temp.path);
      final file = File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'));
      final size = file.lengthSync();

      final matching = _Site(plugins: sized(size));
      expect((await manager(matching).peekOnlineUpdates()).hasUpdates, isFalse);
      await sync(matching);
      expect(matching.requestsMatching('/download'), isEmpty);

      final declared = size + 1;
      final mismatch = _Site(plugins: sized(declared));
      expect((await manager(mismatch).peekOnlineUpdates()).missingPlugins, [
        'אלף',
      ]);
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(mismatch, events: events);

      expect(mismatch.requestsMatching('/download'), hasLength(1));
      expect(outcome.failed, ['אלף']);
      expect(
        warningsOf(events).single,
        strings.syncPluginFileFailed(
          'אלף',
          AppL10n.strings.appDomain.installerSizeMismatch(size, declared),
        ),
      );
      expect(outcome.catalog.plugins.single.localFiles.keys, ['1.0.0']);
      expect(file.lengthSync(), size);
    });
  });

  group('ביטול', () {
    test('ביטול באמצע הורדת בילד עוצר אותה ואינו נרשם ככשל', () async {
      await sync(_Site());

      final bumped = _Site.defaultPlugins(versionA: '1.1.0');
      bumped[1]['version'] = '2.1.0';
      final site = _Site(plugins: bumped);
      var cancelled = false;
      site.beforeResponse = (path) async {
        if (path.endsWith('/download')) cancelled = true;
      };
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(
        site,
        events: events,
        isCancelled: () => cancelled,
      );

      expect(warningsOf(events), isEmpty);
      expect(outcome.failed, isEmpty);
      // המסך אומר "נעצר" לפי זה — לא לפי הלחיצה עצמה.
      expect(outcome.cancelled, isTrue);
      final byId = {for (final p in outcome.catalog.plugins) p.id: p};
      expect(byId['a']!.localFiles.keys, ['1.0.0']);
      expect(byId['b']!.localFiles.keys, ['2.0.0']);
      final store = PluginMirrorStore(temp.path);
      expect(
        File(store.absolutePath('files/a/plugin-1.1.0.otzplugin')).existsSync(),
        isFalse,
      );
      expect(
        File(store.absolutePath('files/b/plugin-2.1.0.otzplugin')).existsSync(),
        isFalse,
      );
      expect(
        File(store.absolutePath('files/a/plugin-1.0.0.otzplugin')).existsSync(),
        isTrue,
      );
    });

    test('ביטול באמצע צילומי המסך משאיר את רשימת הצילומים הקודמת', () async {
      final shots = [
        '/api/plugins/a/shot-0',
        '/api/plugins/a/shot-1',
        '/api/plugins/a/shot-2',
      ];
      final first = await sync(
        _Site(plugins: _Site.defaultPlugins(screenshots: shots)),
      );
      final previousShots = first.plugins.first.screenshotPaths;
      expect(previousShots, hasLength(3));

      final site = _Site(
        plugins: _Site.defaultPlugins(versionA: '1.1.0', screenshots: shots),
      );
      var cancelled = false;
      site.beforeResponse = (path) async {
        if (path.endsWith('/shot-1')) cancelled = true;
      };
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(
        site,
        events: events,
        isCancelled: () => cancelled,
      );

      expect(
        site.requests.where((r) => r.contains('shot-')),
        contains('/api/plugins/a/shot-1'),
      );
      expect(warningsOf(events), isEmpty);
      final a = outcome.catalog.plugins.firstWhere((p) => p.id == 'a');
      expect(a.screenshotPaths, previousShots);
      expect(PluginMirrorSync.screenshotsStampOf(a), '1.0.0');
      expect(a.mediaVersion, '1.1.0');
      final store = PluginMirrorStore(temp.path);
      for (final path in previousShots) {
        expect(File(store.absolutePath(path)).existsSync(), isTrue);
      }
    });

    test('סנכרון שבוטל אינו מושך מבנה חדש ושומר את הקודם', () async {
      await sync(_Site());

      var calls = 0;
      // שני התוספים התחדשו, ולכן לשניהם יש מה להוריד — והביטול תופס באמצע.
      final bumped = _Site.defaultPlugins(versionA: '1.1.0');
      bumped[1]['version'] = '2.1.0';
      final site = _Site(plugins: bumped);
      final catalog = await sync(site, isCancelled: () => ++calls > 1);

      // מה שהספיק להסתנכרן מתעדכן, ומה שכבר היה במראה נשמר — אחרת תוספים
      // שקבצים שלהם על הדיסק היו נעלמים מהמחשב המנותק עד סנכרון מלא.
      expect(catalog.plugins.map((e) => e.id), ['a', 'b']);
      expect(catalog.plugins.first.version, '1.1.0');
      // b לא הגיע תורו: הקטלוג חייב להמשיך לתאר את הקובץ שבמראה, אחרת
      // התכנון הבא היה מדלג עליו והגרסה החדשה לא הייתה יורדת לעולם.
      expect(catalog.plugins.last.version, '2.0.0');
      expect(catalog.categories.single.pluginIds, ['b', 'a']);
      expect(catalog.home.title, 'חנות התוספים של אוצריא');
      expect(site.requests, isNot(contains('/api/plugins/store-home')));
    });
  });

  group('דיווח התקדמות', () {
    test('הסדר: start, תוסף אחר תוסף, done — ומונוטוני', () async {
      final events = <PluginSyncProgress>[];
      await sync(_Site(), events: events);

      expect(events.first.phase, PluginSyncPhase.start);
      expect(events.first.message, strings.syncLoadingCatalog);
      expect(events.last.phase, PluginSyncPhase.done);
      expect(events.last.message, strings.syncDoneCounts(2, 0));
      expect(events.last.fraction, 1.0);

      final counted = [
        for (final e in events)
          if (e.current != null) e,
      ];
      expect(counted.map((e) => e.current), [1, 2, 2]);
      for (final event in counted) {
        expect(event.total, 2);
        expect(event.fraction, inInclusiveRange(0, 1));
      }

      final pluginEvents = events
          .where((e) => e.phase == PluginSyncPhase.plugin && e.current != null)
          .toList();
      expect(pluginEvents.first.message, strings.syncPlugin('אלף', 1, 2));
      expect(pluginEvents.last.message, strings.syncPlugin('בית', 2, 2));
      expect(events.map((e) => e.message), contains(strings.syncCategories));
    });
  });

  group('תוכן מהאתר אינו מתורגם', () {
    tearDown(() => AppL10n.use(AppLanguage.hebrew));

    test('שמות, תיאורים וטקסטי דף הבית נשמרים כמו שהם גם באנגלית', () async {
      AppL10n.use(AppLanguage.english);
      final english = AppL10n.strings.pluginsDomain;

      final events = <PluginSyncProgress>[];
      final catalog = await sync(_Site(), events: events);

      // התוכן — כמו שהאתר שלח.
      expect(catalog.plugins.first.name, 'אלף');
      expect(catalog.categories.single.name, 'כלי לימוד');
      expect(catalog.categories.single.description, 'תוספים שמסייעים בלימוד');
      expect(catalog.home.title, 'חנות התוספים של אוצריא');
      // המסגרת סביבו — מתורגמת.
      expect(events.last.message, english.syncDoneCounts(2, 0));
      expect(events.first.message, english.syncLoadingCatalog);
    });

    test('כותרת ריקה נשארת ריקה — הנפילה לברירת מחדל היא של הממשק', () async {
      final site = _Site()
        ..storeHome = {'settings': const {}, 'categories': const []};
      final catalog = await sync(site);

      expect(catalog.home.title, '');
      expect(catalog.home.isEmpty, isTrue);
    });
  });

  group('זיהוי מותקן אחרי סנכרון', () {
    test('ההשוואה נעשית מול manifestId שחולץ מהקובץ שירד', () async {
      final site = _Site();
      await sync(site);

      // אוצריא מתקינה תחת installed/<manifest.id>/, לא תחת ה-id של האתר.
      final installed = Directory(
        p.join(
          temp.path,
          'otzaria',
          'plugins',
          'installed',
          'manifest-a',
          'current',
        ),
      )..createSync(recursive: true);
      File(p.join(installed.path, 'manifest.json'))
          .writeAsStringSync('{"id":"manifest-a","version":"0.9.0"}');

      final view = await manager(site).load();
      final plugin = view.catalog.plugins.firstWhere((e) => e.id == 'a');

      expect(view.installed, {'manifest-a': '0.9.0'});
      expect(
        plugin.statusAgainst(view.installed),
        PluginInstallStatus.updateAvailable,
      );
      // מפה שממופתחת ב-id של הקטלוג לא מזהה כלום.
      expect(
        plugin.statusAgainst({'a': '0.9.0'}),
        PluginInstallStatus.notInstalled,
      );
    });
  });

  group('תאימות לגרסת אוצריא', () {
    /// תוסף אחד עם שני בילדים: החדש דורש אוצריא 0.9.97, הישן 0.9.95.
    List<Map<String, dynamic>> versioned() => [
          {
            'id': 'a',
            'name': 'אלף',
            'version': '2.0.0',
            'compatibleWith': '0.9.97',
            'downloadUrl': '/api/plugins/a/download',
            'versions': [
              {
                'version': '2.0.0',
                'compatibleWith': '0.9.97',
                'downloadUrl': '/api/plugins/a/download',
                'isLatest': true,
              },
              {
                'version': '1.5.0',
                'compatibleWith': '0.9.95',
                'downloadUrl': '/api/plugins/a@1.5.0/download',
              },
            ],
          },
        ];

    test('אוצריא ישנה מקבלת את הבילד הישן, ולא את האחרון שפורסם', () async {
      final site = _Site(plugins: versioned());
      final catalog = await sync(site, appVersions: ['0.9.96']);

      expect(catalog.plugins.single.localFiles.keys, ['1.5.0']);
      expect(site.requestsMatching('/download'), [
        '/api/plugins/a@1.5.0/download',
      ]);
    });

    test('שתי גרסאות אוצריא בכונן — שני בילדים יורדים, קובץ לכל אחד', () async {
      final site = _Site(plugins: versioned());
      final catalog = await sync(site, appVersions: ['0.9.96', '0.9.97']);

      final plugin = catalog.plugins.single;
      expect(plugin.localFiles.keys.toSet(), {'1.5.0', '2.0.0'});

      final store = PluginMirrorStore(temp.path);
      for (final version in ['1.5.0', '2.0.0']) {
        expect(
          File(store.absolutePath('files/a/plugin-$version.otzplugin'))
              .existsSync(),
          isTrue,
          reason: version,
        );
      }
      // וכל מחשב מקבל את שלו מאותה מראה.
      expect(plugin.installTarget('0.9.96')?.version, '1.5.0');
      expect(plugin.installTarget('0.9.97')?.version, '2.0.0');
    });

    test('שתי הגרסאות נפתרות לאותו בילד — הוא יורד פעם אחת', () async {
      final site = _Site(plugins: versioned());
      await sync(site, appVersions: ['0.9.97', '0.9.98']);

      expect(site.requestsMatching('/download'), ['/api/plugins/a/download']);
    });

    test('בלי אף בילד תואם לא יורד קובץ, וזה אינו כשל', () async {
      final site = _Site(plugins: versioned());
      final events = <PluginSyncProgress>[];
      final outcome = await syncOutcome(
        site,
        events: events,
        appVersions: ['0.9.80'],
      );

      expect(outcome.catalog.plugins.single.localFiles, isEmpty);
      expect(site.requestsMatching('/download'), isEmpty);
      expect(outcome.failed, isEmpty);
      expect(warningsOf(events), isEmpty);
      // ליומן בלבד — המשתמש אינו רואה את זה.
      expect(outcome.incompatible, ['אלף (0.9.95)']);
    });

    test('אוצריא שעודכנה — בילד שאיש לא ביקש זמן רב נמחק מהכונן', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));
      expect(old.existsSync(), isTrue);
      await _ageTargets(
        temp.path,
        PluginMirrorSync.untargetedBuildRetention + const Duration(days: 1),
      );

      final catalog = await sync(
        _Site(plugins: versioned()),
        appVersions: ['0.9.97'],
      );

      expect(catalog.plugins.single.localFiles.keys, ['2.0.0']);
      expect(old.existsSync(), isFalse);
      expect(
        File(store.absolutePath('files/a/plugin-2.0.0.otzplugin')).existsSync(),
        isTrue,
      );
    });

    List<Map<String, dynamic>> site(String latest, List<String> older) => [
          {
            'id': 'a',
            'name': 'אלף',
            'version': latest,
            'compatibleWith': '0.9.97',
            'downloadUrl': '/api/plugins/a/download',
            'versions': [
              {
                'version': latest,
                'compatibleWith': '0.9.97',
                'downloadUrl': '/api/plugins/a/download',
                'isLatest': true,
              },
              for (final v in older)
                {
                  'version': v,
                  'compatibleWith': '0.9.97',
                  'downloadUrl': '/api/plugins/a@$v/download',
                },
            ],
          },
        ];

    List<Map<String, dynamic>> splitSite() {
      final result = site('3.0.0', ['2.0.0', '1.0.0']);
      final plugin = result.single;
      plugin['compatibleWith'] = '0.9.98';
      final versions = plugin['versions'] as List<Map<String, dynamic>>;
      versions.first['compatibleWith'] = '0.9.98';
      for (final entry in versions.skip(1)) {
        entry['maxAppVersion'] = '0.9.97';
      }
      return result;
    }

    const afterWeek = Duration(days: 8);

    test('#335: מחליף בקטלוג שלא ירד אינו מוחק את הבילד הישן', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await _ageTargets(temp.path, afterWeek);

      final remote = _Site(plugins: splitSite());
      final catalog = await sync(remote, appVersions: ['0.9.98']);
      final plugin = catalog.plugins.single;
      final store = PluginMirrorStore(temp.path);
      expect(plugin.localFiles.keys.toSet(), {'1.0.0', '3.0.0'});
      expect(plugin.installTarget('0.9.97')?.version, '1.0.0');
      expect(await store.hasFileFor(plugin, '1.0.0'), isTrue);
      expect(remote.requestsMatching('/download'), ['/api/plugins/a/download']);
    });

    test('#335: קישור הורדה חסר אינו מקצר את תקופת השמירה', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await _ageTargets(temp.path, afterWeek);
      final remote = site('2.0.0', ['1.0.0']);
      remote.single['downloadUrl'] = '';
      final versions = remote.single['versions'] as List<Map<String, dynamic>>;
      versions.first['downloadUrl'] = '';

      final catalog = await sync(
        _Site(plugins: remote),
        appVersions: ['0.9.97'],
      );
      final plugin = catalog.plugins.single;
      expect(plugin.installTarget('0.9.97')?.version, '1.0.0');
      expect(
        await PluginMirrorStore(temp.path).hasFileFor(plugin, '1.0.0'),
        isTrue,
      );
    });

    test('#335: כשל בהורדת המחליף משאיר את הקובץ הישן', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await _ageTargets(temp.path, afterWeek);
      final failing = _Site(plugins: site('2.0.0', ['1.0.0']))
        ..failures['/api/plugins/a/download'] = 500;

      final outcome = await syncOutcome(failing, appVersions: ['0.9.97']);
      final plugin = outcome.catalog.plugins.single;
      expect(outcome.failed, isNotEmpty);
      expect(plugin.localFiles.keys, ['1.0.0']);
      expect(
        await PluginMirrorStore(temp.path).hasFileFor(plugin, '1.0.0'),
        isTrue,
      );
    });

    for (final corrupt in [false, true]) {
      test('#335: מחליף מקומי שאינו יעד סנכרון (פגום=$corrupt)', () async {
        await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
        await sync(
          _Site(plugins: site('2.0.0', ['1.0.0'])),
          appVersions: ['0.9.97'],
        );
        await _ageTargets(temp.path, afterWeek);
        final store = PluginMirrorStore(temp.path);
        if (corrupt) {
          final file =
              File(store.absolutePath('files/a/plugin-2.0.0.otzplugin'));
          file.writeAsBytesSync(List<int>.filled(file.lengthSync(), 0));
        }

        final catalog = await sync(
          _Site(plugins: splitSite()),
          appVersions: ['0.9.98'],
        );
        final plugin = catalog.plugins.single;
        expect(await store.hasFileFor(plugin, '1.0.0'), corrupt);
        expect(plugin.localFiles.containsKey('1.0.0'), corrupt);
        expect(await store.hasFileFor(plugin, '2.0.0'), isTrue);
      });
    }

    test('#335: שינוי SHA-256 במחליף מקומי אינו מוחק את הישן', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await sync(
        _Site(plugins: site('2.0.0', ['1.0.0'])),
        appVersions: ['0.9.97'],
      );
      await _ageTargets(temp.path, afterWeek);
      final remote = splitSite();
      final versions = remote.single['versions'] as List<Map<String, dynamic>>;
      versions[1]['sha256'] = List<String>.filled(64, '0').join();

      final catalog = await sync(
        _Site(plugins: remote),
        appVersions: ['0.9.98'],
      );
      final plugin = catalog.plugins.single;
      expect(plugin.localFiles.keys.toSet(), {'1.0.0', '2.0.0', '3.0.0'});
      expect(
        await PluginMirrorStore(temp.path).hasFileFor(plugin, '1.0.0'),
        isTrue,
      );
    });

    test('#335: ביטול אחרי ההורדה אינו מקצר את תקופת השמירה', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await _ageTargets(temp.path, afterWeek);
      var cancelled = false;
      final remote = _Site(plugins: site('2.0.0', ['1.0.0']))
        ..beforeResponse = (path) async {
          if (path == '/api/plugins/store-home') cancelled = true;
        };

      final catalog = await sync(
        remote,
        appVersions: ['0.9.97'],
        isCancelled: () => cancelled,
      );
      final plugin = catalog.plugins.single;
      expect(cancelled, isTrue);
      expect(plugin.localFiles.keys.toSet(), {'1.0.0', '2.0.0'});
      expect(
        await PluginMirrorStore(temp.path).hasFileFor(plugin, '1.0.0'),
        isTrue,
      );
    });

    test('#335: מחליף שפג תוקפו בעצמו אינו משמש למחיקה', () async {
      await sync(_Site(plugins: site('1.0.0', [])), appVersions: ['0.9.97']);
      await sync(
        _Site(plugins: site('2.0.0', ['1.0.0'])),
        appVersions: ['0.9.97'],
      );
      await _ageTargets(temp.path, afterWeek);
      await _ageTargets(
        temp.path,
        const Duration(days: 61),
        version: '2.0.0',
      );

      final catalog = await sync(
        _Site(plugins: splitSite()),
        appVersions: ['0.9.98'],
      );
      final plugin = catalog.plugins.single;
      final store = PluginMirrorStore(temp.path);
      expect(plugin.localFiles.keys.toSet(), {'1.0.0', '3.0.0'});
      expect(plugin.installTarget('0.9.97')?.version, '1.0.0');
      expect(await store.hasFileFor(plugin, '1.0.0'), isTrue);
      expect(
        File(store.absolutePath('files/a/plugin-2.0.0.otzplugin')).existsSync(),
        isFalse,
      );
    });

    test('#335: בילד שהוחלף נשאר בתוך השבוע הראשון', () async {
      await sync(_Site(plugins: site('2.0.0', [])), appVersions: ['0.9.97']);
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-2.0.0.otzplugin'));
      await _ageTargets(
        temp.path,
        PluginMirrorSync.supersededBuildRetention - const Duration(days: 1),
      );

      await sync(
        _Site(plugins: site('2.1.0', ['2.0.0'])),
        appVersions: ['0.9.97'],
      );

      expect(old.existsSync(), isTrue);
    });

    test('#335: בילד שעדיין עשוי להיבחר נשאר אחרי שבוע', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));
      await _ageTargets(
        temp.path,
        PluginMirrorSync.supersededBuildRetention + const Duration(days: 1),
      );

      await sync(_Site(plugins: versioned()), appVersions: ['0.9.97']);

      expect(old.existsSync(), isTrue);
    });

    test('#335: בילד שבילד חדש מכסה את הטווח שלו נמחק אחרי שבוע', () async {
      await sync(_Site(plugins: site('2.0.0', [])), appVersions: ['0.9.97']);
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-2.0.0.otzplugin'));
      await _ageTargets(
        temp.path,
        PluginMirrorSync.supersededBuildRetention + const Duration(days: 1),
      );

      final catalog = await sync(
        _Site(plugins: site('2.1.0', ['2.0.0'])),
        appVersions: ['0.9.97'],
      );

      expect(catalog.plugins.single.localFiles.keys, ['2.1.0']);
      expect(old.existsSync(), isFalse);
    });

    test('אוצריא שעודכנה זה עתה — הבילד הקודם נשאר לתקופת החסד', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));

      final catalog = await sync(
        _Site(plugins: versioned()),
        appVersions: ['0.9.97'],
      );

      expect(catalog.plugins.single.localFiles.keys.toSet(), {
        '1.5.0',
        '2.0.0',
      });
      expect(old.existsSync(), isTrue);
    });

    test(
      'שני מחשבים מקוונים לסירוגין — בילד של השני אינו נמחק ויורד שוב',
      () async {
        final home = ['0.9.97', '0.9.96'];
        final office = ['0.9.97'];
        final first = _Site(plugins: versioned());
        await sync(first, appVersions: home);
        expect(first.requestsMatching('/download').length, 2);

        final atOffice = _Site(plugins: versioned());
        final catalog = await sync(atOffice, appVersions: office);
        expect(atOffice.requestsMatching('/download'), isEmpty);
        expect(catalog.plugins.single.localFiles.keys.toSet(), {
          '1.5.0',
          '2.0.0',
        });

        final backHome = _Site(plugins: versioned());
        await sync(backHome, appVersions: home);
        expect(backHome.requestsMatching('/download'), isEmpty);

        final reloaded = await PluginMirrorStore(temp.path).load();
        expect(
          reloaded.plugins.single.localFiles.values.map((f) => f.targetedAt),
          everyElement(isNotNull),
        );
      },
    );

    test('בילד שהורד לפי דרישה אינו נמחק בסנכרון שאינו מבקש אותו', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.97']);
      final store = PluginMirrorStore(temp.path);
      final before = (await store.load()).plugins.single;
      expect(before.localFiles.keys, ['2.0.0']);

      final notExecutable = p.join(temp.path, 'not-otzaria.txt');
      File(notExecutable).writeAsStringSync('not a program');
      final onDemand = PluginsManager(
        resolveMirrorDir: () async => temp.path,
        resolvePluginsDir: () async => p.join(temp.path, 'otzaria', 'plugins'),
        baseUrl: 'https://otzaria.test',
        httpClient: MockClient(
          (_) async => http.Response.bytes(
            pluginBytes('{"id":"manifest-a","version":"1.5.0"}'),
            200,
            headers: {
              'content-disposition': 'attachment; filename="plugin.zip"',
            },
          ),
        ),
        otzariaLaunchPath: () async => notExecutable,
      );
      final result = await onDemand.directInstall(before, appVersion: '0.9.96');
      expect(result.success, isFalse);
      expect(result.error, startsWith(strings.otzariaOpenFailed('')));

      final fetched = (await store.load()).plugins.single.localFiles['1.5.0'];
      expect(fetched?.targetedAt, isNotNull);
      expect(fetched!.relativePath, endsWith('.otzplugin'));
      final file = File(store.absolutePath(fetched.relativePath));
      expect(file.existsSync(), isTrue);

      final atOffice = _Site(plugins: versioned());
      final catalog = await sync(atOffice, appVersions: ['0.9.97']);

      expect(catalog.plugins.single.localFiles.keys.toSet(), {
        '1.5.0',
        '2.0.0',
      });
      expect(file.existsSync(), isTrue);
      expect(atOffice.requestsMatching('/download'), isEmpty);
    });

    test('בילד מקטלוג ישן בלי חותמת בקשה נמחק כשאינו מבוקש', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final old = await store.load();
      await store.save(
        PluginCatalog(
          lastSync: old.lastSync,
          categories: old.categories,
          home: old.home,
          plugins: [
            for (final plugin in old.plugins)
              StorePlugin.fromJson(
                plugin.toJson()
                  ..['localFiles'] = {
                    for (final entry in plugin.localFiles.entries)
                      entry.key: entry.value.toJson()..remove('targetedAt'),
                  },
              ),
          ],
        ),
      );

      final catalog = await sync(
        _Site(plugins: versioned()),
        appVersions: ['0.9.97'],
      );

      expect(catalog.plugins.single.localFiles.keys, ['2.0.0']);
      expect(
        File(store.absolutePath('files/a/plugin-1.5.0.otzplugin')).existsSync(),
        isFalse,
      );
    });

    // הרצפה של התוסף עלתה מעל הגרסאות שהכונן נושא, ולכן אין לו עוד בילד
    // תואם. הרשומה יוצאת ריקה והתוסף אינו נכנס ללולאת ההורדה — ובלי שימור
    // מפורש `pruneUnusedFiles` הייתה מוחקת את הקובץ שכבר על הכונן. מחשב
    // מנותק שרץ על גרסה ישנה יותר עדיין מריץ אותו, ובילד ישן עדיף על כלום.
    test('תוסף שאיבד תאימות שומר את הקובץ שכבר על הכונן', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final file = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));
      expect(file.existsSync(), isTrue);

      final outcome = await syncOutcome(
        _Site(plugins: versioned()),
        appVersions: ['0.9.80'],
      );

      expect(outcome.incompatible, ['אלף (0.9.95)']);
      expect(outcome.catalog.plugins.single.localFiles.keys, ['1.5.0']);
      expect(file.existsSync(), isTrue);
    });

    // בלי גרסאות אין בסיס לקבוע מה אינו בשימוש: הבילד התואם שכבר על הכונן
    // אינו נמחק, והסנכרון הבא אינו מוריד אותו שוב.
    test('רשימת גרסאות ריקה אינה מוחקת בילד תואם שאינו החי', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);
      final store = PluginMirrorStore(temp.path);
      final file = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));
      expect(file.existsSync(), isTrue);

      final catalog = await sync(_Site(plugins: versioned()));
      expect(file.existsSync(), isTrue);
      expect(catalog.plugins.single.localFiles.keys, containsAll(['1.5.0']));

      final third = _Site(plugins: versioned());
      await sync(third, appVersions: ['0.9.96']);
      expect(third.requestsMatching('/download'), isEmpty);
    });

    List<Map<String, dynamic>> published(Map<String, String> builds) {
      final entries = [
        for (final e in builds.entries)
          {
            'version': e.key,
            'compatibleWith': e.value,
            'downloadUrl': '/api/plugins/a@${e.key}/download',
            if (e.key == builds.keys.first) 'isLatest': true,
          },
      ];
      return [
        {
          'id': 'a',
          'name': 'אלף',
          'version': builds.keys.first,
          'compatibleWith': builds.values.first,
          'downloadUrl': '/api/plugins/a@${builds.keys.first}/download',
          'versions': entries,
        },
      ];
    }

    test('רשימת גרסאות ריקה מוחקת בילד שכבר אינו מפורסם באתר', () async {
      await sync(
        _Site(plugins: published({'2.0.0': '0.9.97', '1.5.0': '0.9.95'})),
        appVersions: ['0.9.96'],
      );
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.5.0.otzplugin'));
      expect(old.existsSync(), isTrue);

      final site = _Site(plugins: published({'2.0.0': '0.9.97'}));
      final catalog = await sync(site);

      expect(catalog.plugins.single.localFiles.keys, ['2.0.0']);
      expect(old.existsSync(), isFalse);
      expect(
        File(store.absolutePath('files/a/plugin-2.0.0.otzplugin')).existsSync(),
        isTrue,
      );
    });

    test('רשימת גרסאות ריקה שומרת מפורסמים ומוחקת רק את שהוסר', () async {
      final all = {
        '3.0.0': '0.9.98',
        '2.0.0': '0.9.97',
        '1.5.0': '0.9.95',
        '1.0.0': '0.9.90',
      };
      await sync(
        _Site(plugins: published(all)),
        appVersions: ['0.9.96', '0.9.97', '0.9.91'],
      );
      final store = PluginMirrorStore(temp.path);
      File file(String v) =>
          File(store.absolutePath('files/a/plugin-$v.otzplugin'));
      for (final v in ['1.0.0', '1.5.0', '2.0.0']) {
        expect(file(v).existsSync(), isTrue, reason: v);
      }

      final site = _Site(plugins: published({...all}..remove('1.0.0')));
      final catalog = await sync(site);

      expect(site.requestsMatching('/download'), [
        '/api/plugins/a@3.0.0/download',
      ]);
      expect(catalog.plugins.single.localFiles.keys.toSet(), {
        '3.0.0',
        '2.0.0',
        '1.5.0',
      });
      expect(file('3.0.0').existsSync(), isTrue);
      expect(file('2.0.0').existsSync(), isTrue);
      expect(file('1.5.0').existsSync(), isTrue);
      expect(file('1.0.0').existsSync(), isFalse);
    });
    test('בילד שעבר מהכתובת החיה לכתובת עם גרסה אינו יורד שוב', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.97']);

      final moved = [
        {
          'id': 'a',
          'name': 'אלף',
          'version': '3.0.0',
          'compatibleWith': '0.9.98',
          'downloadUrl': '/api/plugins/a/download',
          'versions': [
            {
              'version': '3.0.0',
              'compatibleWith': '0.9.98',
              'downloadUrl': '/api/plugins/a/download',
              'isLatest': true,
            },
            {
              'version': '2.0.0',
              'compatibleWith': '0.9.97',
              'downloadUrl': '/api/plugins/a@2.0.0/download',
            },
          ],
        },
      ];
      final site = _Site(plugins: moved);
      final status =
          await manager(site).peekOnlineUpdates(appVersions: ['0.9.97']);
      expect(status.hasUpdates, isFalse);

      final catalog = await sync(site, appVersions: ['0.9.97']);
      expect(site.requestsMatching('/download'), isEmpty);
      expect(
        catalog.plugins.single.localFileFor('2.0.0')?.sourceUrl,
        'https://otzaria.test/api/plugins/a@2.0.0/download',
      );
    });

    test('הבילד שכבר במראה אינו יורד שוב', () async {
      await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);

      final second = _Site(plugins: versioned());
      await sync(second, appVersions: ['0.9.96']);

      expect(second.requestsMatching('/download'), isEmpty);
    });

    test('בלי גרסאות כלל (מראת תוכנה ריקה) יורד הבילד החי', () async {
      final site = _Site(plugins: versioned());
      final catalog = await sync(site);

      expect(catalog.plugins.single.localFiles.keys, ['2.0.0']);
    });

    /// #253: בלי גרסאות אוצריא נבחר רק הבילד החי, והקודם עדיין מפורסם.
    List<Map<String, dynamic>> released(String live, List<String> all) => [
          {
            'id': 'a',
            'name': 'אלף',
            'version': live,
            'downloadUrl': '/api/plugins/a/download',
            'versions': [
              for (final v in all)
                {
                  'version': v,
                  'downloadUrl': v == live
                      ? '/api/plugins/a/download'
                      : '/api/plugins/a@$v/download',
                  if (v == live) 'isLatest': true,
                },
            ],
          },
        ];

    test('#253: בלי גרסאות אוצריא בילד שאיש לא ביקש זמן רב נמחק', () async {
      await sync(_Site(plugins: released('1.0.0', ['1.0.0'])));
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'));
      expect(old.existsSync(), isTrue);
      await _ageTargets(
        temp.path,
        PluginMirrorSync.untargetedBuildRetention + const Duration(days: 1),
      );

      final catalog = await sync(
        _Site(plugins: released('1.1.0', ['1.1.0', '1.0.0'])),
      );

      expect(catalog.plugins.single.localFiles.keys, ['1.1.0']);
      expect(old.existsSync(), isFalse);
    });

    test('#253: בלי גרסאות אוצריא הבילד הקודם נשאר בתוך חלון השמירה', () async {
      await sync(_Site(plugins: released('1.0.0', ['1.0.0'])));
      final store = PluginMirrorStore(temp.path);
      final old = File(store.absolutePath('files/a/plugin-1.0.0.otzplugin'));

      final catalog = await sync(
        _Site(plugins: released('1.1.0', ['1.1.0', '1.0.0'])),
      );

      expect(catalog.plugins.single.localFiles.keys.toSet(), {
        '1.0.0',
        '1.1.0',
      });
      expect(old.existsSync(), isTrue);
    });

    test(
      'היסטוריית הגרסאות נשמרת בקטלוג, כדי שההכרעה תעבוד גם אופליין',
      () async {
        await sync(_Site(plugins: versioned()), appVersions: ['0.9.96']);

        final reloaded = await PluginMirrorStore(temp.path).load();
        final plugin = reloaded.plugins.single;

        expect(plugin.versions.map((e) => e.version), ['2.0.0', '1.5.0']);
        expect(plugin.compatibleFor('0.9.97')?.version, '2.0.0');
        expect(plugin.installTarget('0.9.96')?.version, '1.5.0');
      },
    );
  });

  // הסנכרון הוא עשרות קבצים קטנים, ורוב הזמן הוא המתנה לשרת. בטור ההמתנות
  // האלה מצטברות; במקביל הן נחלקות.
  group('סנכרון מקבילי', () {
    test('כמה תוספים מסונכרנים בו-זמנית', () async {
      final site = _Site(
        plugins: [
          for (var i = 0; i < 4; i++)
            {
              'id': 'p$i',
              'name': 'תוסף $i',
              'version': '1.0.0',
              'downloadUrl': '/api/plugins/p$i/download',
            },
        ],
      );

      // מחסום: כל הורדה ממתינה עד שארבע נמצאות בו-זמנית. בסנכרון טורי
      // הראשונה תיתקע עד סוף הזמן הקצוב והשיא יישאר 1.
      final barrier = Completer<void>();
      var inFlight = 0;
      var peak = 0;
      site.beforeResponse = (path) async {
        if (!path.endsWith('/download')) return;
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        if (inFlight >= 4 && !barrier.isCompleted) barrier.complete();
        await barrier.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        inFlight--;
      };

      final catalog = await sync(site);
      expect(peak, 4);
      expect(catalog.plugins.length, 4);
      for (final plugin in catalog.plugins) {
        expect(plugin.localFiles, isNotEmpty);
      }
    });

    test('סדר התוספים בקטלוג נשמר גם כשההורדות מסתיימות בסדר אחר', () async {
      final site = _Site(
        plugins: [
          for (var i = 0; i < 4; i++)
            {
              'id': 'p$i',
              'name': 'תוסף $i',
              'version': '1.0.0',
              'downloadUrl': '/api/plugins/p$i/download',
            },
        ],
      );
      // הראשון מסיים אחרון.
      site.beforeResponse = (path) async {
        if (path.contains('/p0/')) {
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(Duration.zero);
          }
        }
      };

      final catalog = await sync(site);
      expect(catalog.plugins.map((e) => e.id), ['p0', 'p1', 'p2', 'p3']);
    });

    test('ביטול לפני שהתור התרוקן אינו מסנכרן את מה שנותר', () async {
      final site = _Site(
        plugins: [
          for (var i = 0; i < 6; i++)
            {
              'id': 'p$i',
              'name': 'תוסף $i',
              'version': '1.0.0',
              'downloadUrl': '/api/plugins/p$i/download',
            },
        ],
      );

      var cancelled = false;
      final outcome = await syncOutcome(site, isCancelled: () => cancelled);
      expect(outcome.fetched, 6);

      // ריצה שנייה על מראה נקייה, שמבוטלת מיד.
      deleteTempDir(temp);
      temp = createTempDir();
      cancelled = true;
      final second = await syncOutcome(site, isCancelled: () => cancelled);
      expect(second.fetched, 0);
      expect(site.requestsMatching('/download'), hasLength(6));
    });
  });

  group('הקשחה', () {
    test('מזהה תוסף שאינו בטוח כמקטע נתיב מדולג ואינו נוגע בדיסק', () async {
      final plugins = _Site.defaultPlugins();
      for (final id in ['../evil', 'a/b', '', 'אלף']) {
        plugins.add({
          'id': id,
          'name': 'רע',
          'version': '1.0.0',
          'downloadUrl': '/api/plugins/evil/download',
        });
      }
      final site = _Site(plugins: plugins);

      final outcome = await syncOutcome(site);

      expect(outcome.catalog.plugins.map((e) => e.id), ['a', 'b']);
      expect(site.requestsMatching('/evil/download'), isEmpty);
      expect(
        Directory(p.join(temp.path, 'plugins', 'files'))
            .listSync()
            .map((e) => p.basename(e.path))
            .toSet(),
        {'a', 'b'},
      );
      expect(Directory(p.join(temp.path, 'evil')).existsSync(), isFalse);
    });

    test('תוסף שכבר במראה ומזההו נדחה עכשיו נשמר בקטלוג עם קבציו ועם אזהרה',
        () async {
      final store = PluginMirrorStore(temp.path);
      await store.ensureDirs();
      final file = File(store.absolutePath('files/alef/plugin-1.0.0.otzplugin'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(pluginBytes('{"id":"alef"}'));
      final seeded = StorePlugin.fromApi(
        {'id': 'אלף', 'name': 'אלף ישן', 'version': '1.0.0'},
        'https://otzaria.test',
      ).copyWith(
        localFiles: {
          '1.0.0': PluginLocalFile(
            relativePath: 'files/alef/plugin-1.0.0.otzplugin',
            fileName: 'plugin.otzplugin',
            ext: '.otzplugin',
            size: file.lengthSync(),
          ),
        },
      );
      await store.save(PluginCatalog(
        lastSync: DateTime.now(),
        plugins: [seeded],
      ));
      final plugins = _Site.defaultPlugins()
        ..add({
          'id': 'אלף',
          'name': 'אלף',
          'version': '2.0.0',
          'downloadUrl': '/api/plugins/evil/download',
        });
      final site = _Site(plugins: plugins);
      final events = <PluginSyncProgress>[];

      final outcome = await syncOutcome(site, events: events);

      expect(outcome.catalog.plugins.map((e) => e.id), ['a', 'b', 'אלף']);
      final kept = outcome.catalog.plugins.last;
      expect(kept.localFiles.keys, ['1.0.0']);
      expect(file.existsSync(), isTrue);
      expect(site.requestsMatching('/evil/download'), isEmpty);
      expect(warningsOf(events),
          contains(strings.syncPluginFileFailed('אלף ישן', 'אלף')));
    });

    test('צילומי מסך של תוסף יורדים במקביל ונשמרים בסדר המקורי', () async {
      final shots = [for (var i = 0; i < 3; i++) '/api/plugins/a/shot-$i'];
      final site = _Site(plugins: _Site.defaultPlugins(screenshots: shots));
      final allStarted = Completer<void>();
      var started = 0;
      site.beforeResponse = (path) async {
        if (!path.contains('/shot-')) return;
        if (++started == 3) allStarted.complete();
        await allStarted.future.timeout(const Duration(seconds: 5));
      };

      final catalog = await sync(site);

      expect(catalog.plugins.first.screenshotPaths, [
        'files/a/screenshot-0.png',
        'files/a/screenshot-1.png',
        'files/a/screenshot-2.png',
      ]);
    });
  });

  group('כשל אחסון (כונן מלא)', () {
    final fullErrno = Platform.isWindows ? 112 : 28;

    Map<String, dynamic> entry(String id,
            {String? image, List<String>? shots}) =>
        {
          'id': id,
          'name': id.toUpperCase(),
          'version': '1.0.0',
          'status': 'stable',
          if (image != null) 'image': image,
          if (shots != null) 'screenshots': shots,
          'downloadUrl': '/api/plugins/$id/download',
        };

    PluginMirrorSync syncer(_Site site, {int plugins = 1, int shots = 1}) =>
        PluginMirrorSync(
          client: PluginStoreClient(
            baseUrl: 'https://otzaria.test',
            client: site.build(),
          ),
          store: PluginMirrorStore(temp.path),
          maxConcurrentPlugins: plugins,
          maxConcurrentScreenshots: shots,
        );

    Future<({PluginSyncOutcome outcome, List<Object> uncaught})> runFailing(
      PluginMirrorSync sync,
      bool Function(String path) failing,
    ) async {
      final uncaught = <Object>[];
      final done = Completer<PluginSyncOutcome>();
      runZonedGuarded(() {
        IOOverrides.runWithIOOverrides(
          () => sync.sync().then(done.complete, onError: done.completeError),
          FailingDiskOverrides(failing, errno: fullErrno),
        );
      }, (error, _) => uncaught.add(error));
      final outcome = await done.future.timeout(const Duration(seconds: 10));
      return (outcome: outcome, uncaught: uncaught);
    }

    String filesOf(String id) => p.join(temp.path, 'plugins', 'files', id);

    test(
        'כונן מלא בתמונה: אין משימות נוספות, מה שהסתיים נשמר, המבנה והניקוי '
        'לא רצים', () async {
      final site = _Site(plugins: [
        entry('x'),
        entry('y', image: '/api/plugins/y/image'),
        entry('z'),
      ]);
      final result = await runFailing(
        syncer(site),
        (path) => path.endsWith('${p.separator}image.download.part'),
      );
      final outcome = result.outcome;

      expect(result.uncaught, isEmpty);
      expect(outcome.storageFailure, isA<StorageFullException>());
      expect(outcome.hasStorageFailure, isTrue);
      expect(outcome.hasIncompleteSync, isTrue);
      expect(outcome.hasFailures, isFalse);
      expect(site.requestsMatching('/api/plugins/y/download'), isEmpty);
      expect(site.requestsMatching('/api/plugins/z/download'), isEmpty);
      expect(site.requestsMatching('/api/plugins/store-home'), isEmpty);
      expect(
        outcome.catalog.plugins.firstWhere((x) => x.id == 'x').localFiles,
        isNotEmpty,
      );
      expect(File(p.join(filesOf('x'), 'plugin-1.0.0.otzplugin')).existsSync(),
          isTrue);
      for (final id in ['y', 'z']) {
        expect(
          outcome.catalog.plugins.firstWhere((x) => x.id == id).localFiles,
          isEmpty,
        );
      }
      expect(File(p.join(filesOf('y'), 'image.download.part')).existsSync(),
          isFalse);

      final retry = await syncOutcome(site..requests.clear());
      expect(retry.storageFailure, isNull);
      expect(
          retry.catalog.plugins.every((x) => x.localFiles.isNotEmpty), isTrue);
    });

    test('במקביליות: משימה שכבר רצה מסיימת ונשמרת, ותורים שלא התחילו נעצרים',
        () async {
      final site = _Site(plugins: [
        entry('p1'),
        entry('p2', image: '/api/plugins/p2/image'),
        entry('p3'),
        entry('p4'),
      ])
        ..stalls.add('/api/plugins/p1/download');
      final result = await runFailing(
        syncer(site, plugins: 2),
        (path) => path.endsWith('${p.separator}image.download.part'),
      );
      final outcome = result.outcome;

      expect(result.uncaught, isEmpty);
      expect(outcome.hasStorageFailure, isTrue);
      expect(site.requestsMatching('/api/plugins/p1/download'), hasLength(1));
      expect(
        outcome.catalog.plugins.firstWhere((x) => x.id == 'p1').localFiles,
        isNotEmpty,
      );
      expect(site.requestsMatching('/api/plugins/p3/download'), isEmpty);
      expect(site.requestsMatching('/api/plugins/p4/download'), isEmpty);
    });

    test(
        'כונן מלא בקובץ התוסף עצמו: נרשם גם ב-failed וגם ב-storageFailure, '
        'ומי שלא הגיעו אליו לא ב-failed', () async {
      final site = _Site(plugins: [entry('x'), entry('y'), entry('z')]);
      final result = await runFailing(
        syncer(site),
        (path) => path.endsWith('plugin-1.0.0.download.part'),
      );
      final outcome = result.outcome;

      expect(result.uncaught, isEmpty);
      expect(outcome.hasStorageFailure, isTrue);
      expect(outcome.failed, ['X']);
      expect(site.requestsMatching('/api/plugins/y/download'), isEmpty);
      expect(site.requestsMatching('/api/plugins/z/download'), isEmpty);
    });

    Future<({PluginSyncOutcome? outcome, Object? error, List<Object> uncaught})>
        runMkdir(PluginMirrorSync sync, String id, int errno) async {
      final uncaught = <Object>[];
      final done = Completer<List<Object?>>();
      runZonedGuarded(() {
        IOOverrides.runWithIOOverrides(
          () => sync.sync().then((o) => done.complete([o, null]),
              onError: (Object e) => done.complete([null, e])),
          FailingMkdirOverrides(
            (path) => path.endsWith('${p.separator}$id'),
            errno: errno,
          ),
        );
      }, (error, _) => uncaught.add(error));
      final r = await done.future.timeout(const Duration(seconds: 10));
      return (
        outcome: r[0] as PluginSyncOutcome?,
        error: r[1],
        uncaught: uncaught
      );
    }

    for (final concurrency in [1, 2]) {
      test(
          'כונן מלא ביצירת תיקיית תוסף (מקביליות $concurrency): הקטלוג '
          'מייצג את מה שהושלם, והשאר לא יורדים', () async {
        final site = _Site(plugins: [
          entry('x'),
          entry('y'),
          entry('z'),
          entry('w'),
        ])
          ..stalls.add('/api/plugins/x/download');
        final r = await runMkdir(
          syncer(site, plugins: concurrency),
          'y',
          fullErrno,
        );

        expect(r.uncaught, isEmpty);
        expect(r.error, isNull);
        final outcome = r.outcome!;
        expect(outcome.hasStorageFailure, isTrue);
        expect(outcome.provesMissingContent, isTrue);
        expect(
          outcome.catalog.plugins.firstWhere((x) => x.id == 'x').localFiles,
          isNotEmpty,
        );
        final saved = await PluginMirrorStore(temp.path).load();
        expect(saved.plugins.firstWhere((x) => x.id == 'x').localFiles,
            isNotEmpty);
        expect(site.requestsMatching('/api/plugins/y/download'), isEmpty);
        expect(site.requestsMatching('/api/plugins/w/download'), isEmpty);
        if (concurrency == 1) {
          expect(site.requestsMatching('/api/plugins/z/download'), isEmpty);
        }
        for (final id in ['y', 'z', 'w']) {
          expect(
            saved.plugins
                .where((x) => x.id == id)
                .expand((x) => x.localFiles.keys),
            isEmpty,
          );
        }
      });
    }

    test('כונן מלא ביצירת תיקייה בתוסף הראשון אינו דורס קטלוג קיים', () async {
      await syncOutcome(_Site(plugins: [entry('x')]));
      final catalogFile = File(p.join(temp.path, 'plugins', 'catalog.json'));
      final before = catalogFile.readAsStringSync();

      final site = _Site(plugins: [
        {...entry('x'), 'version': '2.0.0'},
      ]);
      final r = await runMkdir(syncer(site), 'x', fullErrno);

      expect(r.uncaught, isEmpty);
      expect(r.outcome!.hasStorageFailure, isTrue);
      expect(catalogFile.readAsStringSync(), before);
    });

    test('שגיאת מערכת אחרת ביצירת תיקייה היא כשל נקודתי של תוסף אחד', () async {
      final site = _Site(plugins: [entry('x'), entry('y'), entry('z')]);
      final r = await runMkdir(syncer(site), 'y', 5);

      expect(r.error, isNull);
      final outcome = r.outcome!;
      expect(outcome.hasStorageFailure, isFalse);
      expect(outcome.failed, ['Y']);
      expect(site.requestsMatching('/api/plugins/z/download'), hasLength(1));
    });

    test('כונן מלא בשמירת הקטלוג נזרק כ-StorageFullException', () async {
      final site = _Site(plugins: [entry('x')]);
      final sync = syncer(site);
      final uncaught = <Object>[];
      final done = Completer<Object?>();
      runZonedGuarded(() {
        IOOverrides.runWithIOOverrides(
          () => sync.sync().then((_) => done.complete(null),
              onError: (Object e) => done.complete(e)),
          FailingDiskOverrides(
            (path) => path.contains('catalog.json.') && path.endsWith('.tmp'),
            errno: fullErrno,
          ),
        );
      }, (error, _) => uncaught.add(error));
      final error = await done.future.timeout(const Duration(seconds: 10));

      expect(uncaught, isEmpty);
      expect(error, isA<StorageFullException>());
    });

    test('כונן מלא בצילום מסך עוצר את שאר הצילומים ואת קובץ התוסף', () async {
      final site = _Site(plugins: [
        entry('s', shots: [
          '/api/plugins/s/shot-0',
          '/api/plugins/s/shot-1',
          '/api/plugins/s/shot-2',
        ]),
      ]);
      final result = await runFailing(
        syncer(site),
        (path) => path.endsWith('screenshot-0.download.part'),
      );

      expect(result.uncaught, isEmpty);
      expect(result.outcome.hasStorageFailure, isTrue);
      expect(site.requestsMatching('shot-1'), isEmpty);
      expect(site.requestsMatching('shot-2'), isEmpty);
      expect(site.requestsMatching('/api/plugins/s/download'), isEmpty);
    });

    test('כשל כתיבה שאינו אחסון נשאר אזהרה נקודתית ולא עוצר', () async {
      final site = _Site(plugins: [
        entry('x'),
        entry('y', image: '/api/plugins/y/image'),
        entry('z'),
      ]);
      final uncaught = <Object>[];
      final done = Completer<PluginSyncOutcome>();
      runZonedGuarded(() {
        IOOverrides.runWithIOOverrides(
          () => syncer(site)
              .sync()
              .then(done.complete, onError: done.completeError),
          FailingDiskOverrides(
            (path) => path.endsWith('${p.separator}image.download.part'),
            errno: 5,
          ),
        );
      }, (error, _) => uncaught.add(error));
      final outcome = await done.future.timeout(const Duration(seconds: 10));

      expect(uncaught, isEmpty);
      expect(outcome.hasStorageFailure, isFalse);
      expect(outcome.incompleteMedia, ['Y']);
      expect(site.requestsMatching('/api/plugins/z/download'), hasLength(1));
      expect(outcome.catalog.plugins.every((x) => x.localFiles.isNotEmpty),
          isTrue);
    });
  });
}
