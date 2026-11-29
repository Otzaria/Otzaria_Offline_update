import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';
import 'package:test/test.dart';

import 'support.dart';

/// אתר מדומה: ארבעה תוספים, קטגוריה `study` (a, b) וקטגוריה `tools` (c).
class _Site {
  final List<String> requests = [];
  bool categoriesFail = false;

  final List<Map<String, Object>> plugins = [
    for (final id in ['a', 'b', 'c', 'd'])
      {
        'id': id,
        'name': 'תוסף $id',
        'version': '1.0.0',
        'status': 'stable',
        'image': '/api/plugins/$id/image',
        'downloadUrl': '/api/plugins/$id/download',
      },
  ];

  final members = {
    'study': ['a', 'b'],
    'tools': ['c'],
  };

  http.Client build() => MockClient((request) async {
        final path = request.url.path;
        requests.add(path);
        if (path == '/api/plugins') return jsonResponse(plugins);
        if (path == '/api/plugins/store-home') {
          if (categoriesFail) return http.Response('nope', 500);
          return jsonResponse({
            'settings': {'homeTitle': 'חנות'},
            'categories': [
              for (final slug in members.keys)
                {'slug': slug, 'name': slug, 'showOnHome': false},
            ],
          });
        }
        if (path.startsWith('/api/plugins/categories/')) {
          final slug = path.split('/').last;
          return jsonResponse({
            'slug': slug,
            'name': slug,
            'plugins': [
              for (final id in members[slug] ?? const <String>[]) {'id': id},
            ],
          });
        }
        if (path.endsWith('/download')) {
          final id = path.split('/')[3];
          return http.Response.bytes(
            pluginBytes('{"id":"manifest-$id","version":"1.0.0"}'),
            200,
            headers: {
              'content-disposition':
                  "attachment; filename*=UTF-8''plugin.otzplugin",
            },
          );
        }
        return http.Response.bytes(
          const [137, 80, 78, 71, 13, 10, 26, 10],
          200,
          headers: {'content-type': 'image/png'},
        );
      });

  List<String> get downloads =>
      requests.where((path) => path.endsWith('/download')).toList();
}

class _UnreadableFile implements File {
  _UnreadableFile(this._real);

  final File _real;

  @override
  String get path => _real.path;
  @override
  Future<bool> exists() => _real.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      Future.error(FileSystemException('locked', path));
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  sandboxRealDataRoot();
  late Directory temp;

  setUp(() => temp = createTempDir());
  tearDown(() => deleteTempDir(temp));

  PluginsManager manager(_Site site) => PluginsManager(
        resolveMirrorDir: () async => temp.path,
        resolvePluginsDir: () async => p.join(temp.path, 'otzaria', 'plugins'),
        baseUrl: 'https://otzaria.test',
        httpClient: site.build(),
      );

  PluginMirrorStore mirror() => PluginMirrorStore(temp.path);

  Future<void> saveFilter(PluginDownloadFilter filter) =>
      PluginDownloadFilterStore(mirror().pluginsDir).save(filter);

  Map<String, StorePlugin> byId(PluginCatalog catalog) => {
        for (final plugin in catalog.plugins) plugin.id: plugin,
      };

  bool hasFiles(String id) {
    final dir = Directory(mirror().pluginDir(id));
    return dir.existsSync() && dir.listSync().isNotEmpty;
  }

  group('PluginDownloadFilter', () {
    test('בלי סינון פעיל הכול כלול', () {
      expect(PluginDownloadFilter.none.isActive, isFalse);
      expect(
        PluginDownloadFilter.none.decide('x', const ['s']),
        PluginDownloadDecision.include,
      );
      const onlyIncludes = PluginDownloadFilter(decisions: {'a': true});
      expect(onlyIncludes.isActive, isFalse);
      expect(onlyIncludes.allows('zzz', const []), isTrue);
    });

    test('החלטה מפורשת גוברת על קטגוריה', () {
      const filter = PluginDownloadFilter(
        decisions: {'a': true, 'b': false},
        excludedCategories: {'s'},
      );
      expect(filter.decide('a', const ['s']), PluginDownloadDecision.include);
      expect(filter.decide('b', const []), PluginDownloadDecision.exclude);
    });

    test('קטגוריה מוחרגת מחריגה רק כשכל הקטגוריות של התוסף מוחרגות', () {
      const filter = PluginDownloadFilter(excludedCategories: {'s', 't'});
      expect(filter.decide('x', const ['s']), PluginDownloadDecision.exclude);
      expect(
        filter.decide('x', const ['s', 't']),
        PluginDownloadDecision.exclude,
      );
      expect(
        filter.decide('x', const ['s', 'u']),
        PluginDownloadDecision.undecided,
      );
      expect(filter.decide('x', const []), PluginDownloadDecision.undecided);
    });

    test('fromJson סובלני: שדות פגומים נופלים לברירת מחדל', () {
      expect(PluginDownloadFilter.fromJson('junk'), PluginDownloadFilter.none);
      expect(PluginDownloadFilter.fromJson(null), PluginDownloadFilter.none);
      final filter = PluginDownloadFilter.fromJson({
        'plugins': {'a': false, 'b': 'no', 'c': 1, 'd': true},
        'excludedCategories': ['s', 3, '', null],
      });
      expect(filter.decisions, {'a': false, 'd': true});
      expect(filter.excludedCategories, {'s'});
      expect(
        PluginDownloadFilter.fromJson({'plugins': [], 'excludedCategories': 5}),
        PluginDownloadFilter.none,
      );
    });

    test('toJson וחזרה', () {
      const filter = PluginDownloadFilter(
        decisions: {'a': true, 'b': false},
        excludedCategories: {'t', 's'},
      );
      final json = filter.toJson();
      expect(json['version'], 1);
      expect(json['excludedCategories'], ['s', 't']);
      expect(PluginDownloadFilter.fromJson(json), filter);
    });
  });

  group('PluginDownloadFilterStore', () {
    test('שמירה וטעינה; לא פעיל מוחק את הקובץ', () async {
      final store = PluginDownloadFilterStore(p.join(temp.path, 'plugins'));
      expect(await store.load(), PluginDownloadFilter.none);

      const active = PluginDownloadFilter(decisions: {'a': false});
      await store.save(active);
      expect(File(store.path).existsSync(), isTrue);
      expect(await store.load(), active);

      await store.save(const PluginDownloadFilter(decisions: {'a': true}));
      expect(File(store.path).existsSync(), isFalse);
      expect(await store.load(), PluginDownloadFilter.none);
    });

    test('קובץ פגום = אין סינון', () async {
      final store = PluginDownloadFilterStore(p.join(temp.path, 'plugins'));
      Directory(store.pluginsDir).createSync(recursive: true);
      File(store.path).writeAsStringSync('{not json');
      expect(await store.load(), PluginDownloadFilter.none);
    });

    test('JSON שאינו Map או בעל סוגים שגויים = אין סינון', () async {
      final store = PluginDownloadFilterStore(p.join(temp.path, 'plugins'));
      Directory(store.pluginsDir).createSync(recursive: true);
      for (final text in [
        '[1,2]',
        '"x"',
        '{"plugins":5,"excludedCategories":"a"}'
      ]) {
        File(store.path).writeAsStringSync(text);
        expect(await store.load(), PluginDownloadFilter.none, reason: text);
      }
    });

    test('כשל קריאה בקובץ קיים זורק ואינו הופך לאין סינון', () async {
      final store = PluginDownloadFilterStore(p.join(temp.path, 'plugins'));
      Directory(store.pluginsDir).createSync(recursive: true);
      final real = File(store.path);
      real.writeAsStringSync('{"plugins":{"a":false}}');
      await IOOverrides.runZoned(
        () => expectLater(store.load(), throwsA(isA<FileSystemException>())),
        createFile: (_) => _UnreadableFile(real),
      );
    });
  });

  group('StorePlugin.filteredOut', () {
    final base = StorePlugin.fromApi(
      {'id': 'a', 'name': 'x', 'version': '1.0.0'},
      'https://otzaria.test',
    );

    test('ברירת מחדל אינה מסורלת', () {
      expect(base.filteredOut, isFalse);
      expect(base.toJson().containsKey('filteredOut'), isFalse);
      expect(StorePlugin.fromJson(base.toJson()).filteredOut, isFalse);
    });

    test('מסורלת וחוזרת, ו-copyWith משנה', () {
      final cut = base.copyWith(filteredOut: true);
      expect(cut.toJson()['filteredOut'], isTrue);
      expect(StorePlugin.fromJson(cut.toJson()).filteredOut, isTrue);
      expect(cut, isNot(base));
      expect(cut.copyWith(filteredOut: false), base);
      expect(cut.copyWith().filteredOut, isTrue);
    });
  });

  group('סנכרון עם סינון', () {
    test('בלי סינון: הכול יורד והמבנה נמשך אחרי ההורדות', () async {
      final site = _Site();
      final outcome = await manager(site).sync();
      expect(outcome.catalog.plugins.every((x) => !x.filteredOut), isTrue);
      expect(outcome.filteredOut, isEmpty);
      expect(site.downloads, hasLength(4));
      expect(
        site.requests.indexOf('/api/plugins/store-home'),
        greaterThan(site.requests.indexOf('/api/plugins/a/download')),
      );
    });

    test('תוסף שהוחלט עליו כלא-להוריד אינו יורד; והמבנה נמשך לפני ההורדות',
        () async {
      await saveFilter(
        const PluginDownloadFilter(
          decisions: {'a': true, 'b': false, 'c': true, 'd': true},
        ),
      );
      final site = _Site();
      final outcome = await manager(site).sync();
      final plugins = byId(outcome.catalog);

      expect(site.downloads, isNot(contains('/api/plugins/b/download')));
      expect(site.downloads, hasLength(3));
      expect(plugins['b']!.filteredOut, isTrue);
      expect(plugins['b']!.localFiles, isEmpty);
      expect(plugins['b']!.imagePath, isNull);
      expect(plugins['a']!.filteredOut, isFalse);
      expect(plugins['a']!.localFiles, isNotEmpty);
      expect(outcome.filteredOut, ['תוסף b']);
      expect(outcome.skipped, 0);
      expect(hasFiles('b'), isFalse);
      // המבנה נמשך פעם אחת בלבד, לפני ההורדה הראשונה.
      expect(
        site.requests.where((path) => path == '/api/plugins/store-home'),
        hasLength(1),
      );
      expect(
        site.requests.indexOf('/api/plugins/store-home'),
        lessThan(site.requests.indexOf('/api/plugins/a/download')),
      );
      expect(plugins['a']!.categorySlugs, ['study']);
      expect(outcome.hasFailures, isFalse);
      expect(outcome.incompatible, isEmpty);
    });

    test('תוסף חדש שלא הוחלט עליו אינו יורד', () async {
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      final site = _Site();
      final outcome = await manager(site).sync();
      expect(site.downloads, ['/api/plugins/a/download']);
      expect(outcome.skipped, 0);
      final plugins = byId(outcome.catalog);
      for (final id in ['b', 'c', 'd']) {
        expect(plugins[id]!.filteredOut, isTrue, reason: id);
      }
      expect(hasFiles('c'), isFalse);
    });

    test('תוסף חדש בקטגוריה מוחרגת מוחרג אוטומטית', () async {
      await saveFilter(
        const PluginDownloadFilter(
          decisions: {'a': true, 'b': true, 'd': true},
          excludedCategories: {'tools'},
        ),
      );
      final site = _Site();
      final outcome = await manager(site).sync();
      final plugins = byId(outcome.catalog);
      expect(plugins['c']!.filteredOut, isTrue);
      expect(plugins['c']!.categorySlugs, ['tools']);
      expect(site.downloads, isNot(contains('/api/plugins/c/download')));
      expect(outcome.filteredOut, ['תוסף c']);
    });

    test('תוסף שירד קודם ועכשיו מסונן נמחק מהכונן ונשמרת הרשומה', () async {
      final site = _Site();
      await manager(site).sync();
      expect(hasFiles('b'), isTrue);

      await saveFilter(
        const PluginDownloadFilter(
          decisions: {'a': true, 'b': false, 'c': true, 'd': true},
        ),
      );
      final outcome = await manager(_Site()).sync();
      expect(hasFiles('b'), isFalse);
      expect(hasFiles('a'), isTrue);
      final saved = byId(await mirror().load());
      expect(saved['b']!.filteredOut, isTrue);
      expect(saved['b']!.name, 'תוסף b');
      expect(saved['b']!.localFiles, isEmpty);
      expect(outcome.catalog.plugins, hasLength(4));
    });

    test('הסרת הסינון מורידה שוב את מה שסונן', () async {
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      await manager(_Site()).sync();
      await saveFilter(PluginDownloadFilter.none);

      final site = _Site();
      final outcome = await manager(site).sync();
      final plugins = byId(outcome.catalog);
      expect(plugins.values.every((x) => !x.filteredOut), isTrue);
      expect(plugins['b']!.localFiles, isNotEmpty);
      expect(plugins['b']!.imagePath, isNotNull);
      expect(hasFiles('b'), isTrue);
      // a כבר היה במראה.
      expect(site.downloads, isNot(contains('/api/plugins/a/download')));
    });

    test('ביטול באמצע אינו מוחק קבצים של תוסף מסונן', () async {
      await manager(_Site()).sync();
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      final outcome = await manager(_Site()).sync(isCancelled: () => true);
      expect(outcome.cancelled, isTrue);
      expect(hasFiles('b'), isTrue);
    });

    test('כשל במבנה עם סינון פעיל אינו מפיל את הסנכרון', () async {
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      final site = _Site()..categoriesFail = true;
      final outcome = await manager(site).sync();
      expect(outcome.catalog.plugins, hasLength(4));
      expect(site.downloads, ['/api/plugins/a/download']);
    });
  });

  group('הצצה עם סינון', () {
    test('מוחרג וידוע-לא-מוחלט מדולגים; לא-ידוע-לא-מוחלט חדש בלי בתים',
        () async {
      await manager(_Site()).sync();
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      await manager(_Site()).applyDownloadFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );

      final site = _Site();
      site.plugins.add(<String, Object>{
        'id': 'e',
        'name': 'תוסף e',
        'version': '1.0.0',
        'status': 'stable',
        'downloadUrl': '/api/plugins/e/download',
        'versions': [
          {
            'version': '1.0.0',
            'downloadUrl': '/api/plugins/e/download',
            'fileSize': 500,
          },
        ],
      });
      final status = await manager(site).peekOnlineUpdates();
      expect(status.newPlugins, ['תוסף e']);
      expect(status.updatedPlugins, isEmpty);
      expect(status.missingPlugins, isEmpty);
      expect(status.pendingBytes, 0);
      expect(site.downloads, isEmpty);
    });

    test('compare: תוסף מוחרג שאינו במראה אינו חדש', () {
      final status = PluginOnlinePeek.compare(
        remote: [
          {
            'id': 'x',
            'name': 'x',
            'version': '1.0.0',
            'downloadUrl': '/api/plugins/x/download',
          },
        ],
        local: PluginCatalog.empty,
        baseUrl: 'https://otzaria.test',
        presentBuilds: const {},
        filter: const PluginDownloadFilter(decisions: {'x': false}),
      );
      expect(status.newPlugins, isEmpty);
      expect(status.pendingBytes, 0);
    });

    test('תוסף חדש בקטגוריה מוחרגת אינו מדווח; בקטגוריה אחרת — חדש בלי בתים',
        () async {
      await manager(_Site()).sync();
      const filter = PluginDownloadFilter(
        decisions: {'a': true, 'b': true, 'c': true, 'd': true},
        excludedCategories: {'tools'},
      );
      await saveFilter(filter);
      Map<String, Object> extra(String id) => {
            'id': id,
            'name': 'תוסף $id',
            'version': '1.0.0',
            'status': 'stable',
            'downloadUrl': '/api/plugins/$id/download',
            'versions': [
              {
                'version': '1.0.0',
                'downloadUrl': '/api/plugins/$id/download',
                'fileSize': 500,
              },
            ],
          };

      final site = _Site()
        ..plugins.addAll([extra('e'), extra('f')])
        ..members['tools']!.add('e')
        ..members['study']!.add('f');
      final status = await manager(site).peekOnlineUpdates();
      expect(status.newPlugins, ['תוסף f']);
      expect(status.pendingBytes, 0);
      expect(site.downloads, isEmpty);
    });

    test('בלי סינון קטגוריות ההצצה אינה מושכת מבנה', () async {
      await manager(_Site()).sync();
      await saveFilter(const PluginDownloadFilter(decisions: {'b': false}));
      final site = _Site();
      site.plugins.add(<String, Object>{
        'id': 'e',
        'name': 'e',
        'version': '1.0.0',
        'status': 'stable',
        'downloadUrl': '/api/plugins/e/download',
      });
      await manager(site).peekOnlineUpdates();
      expect(
        site.requests.where((path) => path.contains('categories')),
        isEmpty,
      );
    });

    test('בלי סינון ההצצה כמו קודם', () async {
      final status = await manager(_Site()).peekOnlineUpdates();
      expect(status.newPlugins, hasLength(4));
    });
  });

  group('PluginsManager: החלת סינון', () {
    test('מסמן, מוחק תיקיות ומחזיר בתים; והחזרה מנקה את הסימון', () async {
      final m = manager(_Site());
      await m.sync();
      const next = PluginDownloadFilter(
        decisions: {'a': true, 'b': false, 'c': true, 'd': true},
      );

      final preview = await m.downloadFilterImpact(next);
      expect([for (final r in preview.removed) r.id], ['b']);
      expect(preview.removed.single.name, 'תוסף b');
      expect(preview.totalBytes, greaterThan(0));
      expect(hasFiles('b'), isTrue);

      final impact = await m.applyDownloadFilter(next);
      expect(impact.totalBytes, preview.totalBytes);
      expect(impact.isEmpty, isFalse);
      expect(hasFiles('b'), isFalse);
      expect(hasFiles('a'), isTrue);
      final saved = byId(await mirror().load());
      expect(saved['b']!.filteredOut, isTrue);
      expect(saved['b']!.localFiles, isEmpty);
      expect(saved['b']!.imagePath, isNull);
      expect(saved['a']!.filteredOut, isFalse);
      expect(await m.loadDownloadFilter(), next);

      // כבר מסונן: אין מה למחוק.
      expect((await m.applyDownloadFilter(next)).isEmpty, isTrue);

      final undone = await m.applyDownloadFilter(PluginDownloadFilter.none);
      expect(undone.isEmpty, isTrue);
      expect(byId(await mirror().load())['b']!.filteredOut, isFalse);
      expect(
        File(PluginDownloadFilterStore(mirror().pluginsDir).path).existsSync(),
        isFalse,
      );
    });

    test('אישור שאינו מכסה את המחיקות זורק לפני שנכתב דבר', () async {
      final m = manager(_Site());
      await m.sync();
      final before = File(mirror().catalogPath).readAsStringSync();
      const next = PluginDownloadFilter(
        decisions: {'a': true, 'b': false, 'c': false, 'd': true},
      );

      await expectLater(
        m.applyDownloadFilter(next, confirmedRemovals: {'b'}),
        throwsA(isA<PluginFilterImpactChanged>()),
      );
      expect(await m.loadDownloadFilter(), PluginDownloadFilter.none);
      expect(File(mirror().catalogPath).readAsStringSync(), before);
      expect(hasFiles('b'), isTrue);
      expect(hasFiles('c'), isTrue);

      final impact = await m.applyDownloadFilter(
        next,
        confirmedRemovals: {'b', 'c', 'z'},
      );
      expect([for (final r in impact.removed) r.id], ['b', 'c']);
      expect(hasFiles('c'), isFalse);
    });

    test('קטגוריה מוחרגת פוגעת בתוספים שכולם בה, לפי הקטגוריות במראה',
        () async {
      final m = manager(_Site());
      await m.sync();
      final impact = await m.applyDownloadFilter(
        const PluginDownloadFilter(excludedCategories: {'tools'}),
      );
      // בסינון פעיל כל תוסף שלא הוחלט עליו נחשב לא-מורד.
      expect(
        [for (final r in impact.removed) r.id]..sort(),
        ['a', 'b', 'c', 'd'],
      );
    });
  });

  group('fetchSelection', () {
    test('מחזיר מה שהאתר מציע ולא כותב דבר', () async {
      await manager(_Site()).sync();
      await saveFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      await manager(_Site()).applyDownloadFilter(
        const PluginDownloadFilter(decisions: {'a': true, 'b': false}),
      );
      final before = File(mirror().catalogPath).readAsStringSync();

      final snapshot = await manager(_Site()).fetchSelection();
      expect([for (final x in snapshot.plugins) x.id], ['a', 'b', 'c', 'd']);
      expect(snapshot.plugins.first.categorySlugs, ['study']);
      expect(snapshot.categories.map((c) => c.slug), ['study', 'tools']);
      expect(snapshot.categories.first.pluginIds, ['a', 'b']);
      expect(snapshot.filter.decisions, {'a': true, 'b': false});
      expect(snapshot.onDrive, {'a'});
      expect(File(mirror().catalogPath).readAsStringSync(), before);
    });

    test('קטלוג חי ריק מול מראה מלאה נדחה', () async {
      await manager(_Site()).sync();
      final empty = _Site()..plugins.clear();
      await expectLater(
        manager(empty).fetchSelection(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            AppL10n.strings.pluginsDomain.syncEmptyCatalogRejected,
          ),
        ),
      );
    });

    test('כשל בקטגוריות אינו זורק; כשל בקטלוג כן', () async {
      final soft = _Site()..categoriesFail = true;
      final snapshot = await manager(soft).fetchSelection();
      expect(snapshot.plugins, hasLength(4));
      expect(snapshot.categories, isEmpty);

      final dead = PluginsManager(
        resolveMirrorDir: () async => temp.path,
        baseUrl: 'https://otzaria.test',
        httpClient: MockClient((_) async => http.Response('x', 500)),
      );
      await expectLater(dead.fetchSelection(), throwsA(anything));
    });
  });
}
