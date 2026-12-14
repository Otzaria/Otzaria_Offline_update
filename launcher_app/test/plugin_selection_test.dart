import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/services/plugin_groups_store.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:plugins_manager/plugins_manager.dart';

import 'test_support.dart';

/// בחירה מרובה של תוספים וקבוצות שמורות ב-[PluginsModuleController].
void main() {
  late Directory tempDir;

  StorePlugin plugin(String id, String name) => StorePlugin.fromApi({
        'id': id,
        'name': name,
        'status': 'stable',
        'version': '1.0.0',
      }, 'https://otzaria.org')
          .copyWith(manifestId: id);

  PluginsModuleController create() => PluginsModuleController(
        mirrorRootDir: p.join(tempDir.path, 'mirror'),
        prefsDir: p.join(tempDir.path, 'prefs'),
      );

  Future<PluginsModuleController> loaded() async {
    final c = create();
    addTearDown(c.dispose);
    await PluginMirrorStore(p.join(tempDir.path, 'mirror')).save(
      PluginCatalog(
        plugins: [plugin('a', 'א'), plugin('b', 'ב'), plugin('c', 'ג')],
      ),
    );
    await c.load();
    return c;
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('plugin-selection-');
    AppLogger.resetForTest();
    await AppLogger.init(tempDir.path);
    AppL10n.use(AppLanguage.hebrew);
  });

  tearDown(() async {
    await AppLogger.maybeInstance?.flush();
    AppLogger.resetForTest();
    await deleteTempDir(tempDir);
  });

  test('סימון והסרת סימון, בסדר הקטלוג', () async {
    final c = await loaded();

    c.toggleSelected(c.byId('c')!);
    c.toggleSelected(c.byId('a')!);
    expect([for (final x in c.selectedPlugins) x.id], ['a', 'c']);
    expect(c.isSelected(c.byId('a')!), isTrue);

    c.toggleSelected(c.byId('a')!);
    expect(c.selectedCount, 1);
    expect(c.isSelected(c.byId('a')!), isFalse);
  });

  test('הסינון "מסומנים" מציג רק אותם, וחוזר ל"הכול" כשהסימון מתרוקן',
      () async {
    final c = await loaded();
    c.toggleSelected(c.byId('b')!);

    c.setInstallFilter(PluginInstallFilter.selected);
    expect([for (final x in c.filtered) x.id], ['b']);

    c.toggleSelected(c.byId('b')!);
    expect(c.installFilter, PluginInstallFilter.all);
    expect(c.filtered.length, 3);
  });

  test('"ניקוי הסימון" מסיר הכול ומוציא מהסינון', () async {
    final c = await loaded();
    c.selectPlugins(c.plugins);
    c.setInstallFilter(PluginInstallFilter.selected);
    expect(c.selectedCount, 3);

    c.clearSelection();

    expect(c.selectedCount, 0);
    expect(c.installFilter, PluginInstallFilter.all);
  });

  test('קבוצה נשמרת, נטענת בהרצה הבאה, ומחליפה את הסימון', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    c.toggleSelected(c.byId('c')!);

    expect(await c.saveSelectionAsGroup('  שלי  '), isTrue);
    expect(c.groups.single.name, 'שלי');

    final next = create();
    addTearDown(next.dispose);
    await next.load();
    expect(next.groups.single.ids, ['a', 'c']);

    next.toggleSelected(next.byId('b')!);
    next.applyGroup(next.groups.single);
    expect([for (final x in next.selectedPlugins) x.id], ['a', 'c']);
    expect(next.isGroupSelected(next.groups.single), isTrue);
  });

  test('שם קבוצה קיים מוחלף במקומו; שם ריק או בלי סימון — לא נשמר', () async {
    final c = await loaded();
    expect(await c.saveSelectionAsGroup('x'), isFalse);

    c.toggleSelected(c.byId('a')!);
    expect(await c.saveSelectionAsGroup('   '), isFalse);
    await c.saveSelectionAsGroup('קבוצה');
    c.toggleSelected(c.byId('b')!);
    await c.saveSelectionAsGroup('קבוצה');

    expect(c.groups.length, 1);
    expect(c.groups.single.ids, ['a', 'b']);
  });

  test('מזהה שהוסר מהחנות נשמט מהקבוצה בלי לשבור', () async {
    await PluginGroupsStore(p.join(tempDir.path, 'prefs')).save(
      const [
        PluginGroup(name: 'ישנה', ids: ['a', 'gone'])
      ],
    );
    final c = await loaded();

    c.applyGroup(c.groups.single);

    expect([for (final x in c.selectedPlugins) x.id], ['a']);
  });

  test('מחיקת קבוצה נשמרת בדיסק', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    await c.saveSelectionAsGroup('למחיקה');

    await c.deleteGroup(c.groups.single);

    expect(c.groups, isEmpty);
    expect(
      await PluginGroupsStore(p.join(tempDir.path, 'prefs')).load(),
      isEmpty,
    );
  });

  test('כשל כתיבה של קבוצה מדווח ואינו מתחזה לשמירה', () async {
    final blocked = File(p.join(tempDir.path, 'not-a-directory'))
      ..writeAsStringSync('unchanged');
    final store = PluginGroupsStore(blocked.path);

    await expectLater(
      store.save(const [
        PluginGroup(name: 'group', ids: ['a'])
      ]),
      throwsA(isA<FileSystemException>()),
    );
    expect(blocked.readAsStringSync(), 'unchanged');
  });

  test('סימון נשאר לפי מזהה אחרי החלפת רשומות הקטלוג', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    expect(c.selectedPlugins.single.name, 'א');

    c.plugins = [plugin('a', 'שם חדש'), plugin('b', 'ב')];
    expect(c.selectedPlugins.single.name, 'שם חדש');
    c.plugins = [plugin('b', 'ב')];
    expect(c.selectedCount, 0);
  });

  test('טעינה שהסירה את המסומנים מנקה גם את הסינון והמונה', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    c.setInstallFilter(PluginInstallFilter.selected);
    expect(c.selectedPlugins.single.id, 'a');
    expect(c.filtered.single.id, 'a');
    await PluginMirrorStore(p.join(tempDir.path, 'mirror')).save(
      PluginCatalog(plugins: [plugin('b', 'ב')]),
    );

    await c.load();

    expect(c.selectedCount, 0);
    expect(c.installFilter, PluginInstallFilter.all);
    expect(c.filtered.single.id, 'b');
  });

  test('כשל שמירה או מחיקה משאיר את הקבוצות הקיימות ללא שינוי', () async {
    final blocked = File(p.join(tempDir.path, 'not-a-directory'))
      ..writeAsStringSync('unchanged');
    const old = PluginGroup(name: 'old', ids: ['a']);
    final c = PluginsModuleController(
      mirrorRootDir: p.join(tempDir.path, 'mirror'),
      prefsDir: blocked.path,
    )
      ..plugins = [plugin('a', 'א')]
      ..groups = [old];
    addTearDown(c.dispose);
    c.selectPlugins(c.plugins);

    await expectLater(
      c.saveSelectionAsGroup('new'),
      throwsA(isA<FileSystemException>()),
    );
    expect(c.groups, [old]);
    await expectLater(c.deleteGroup(old), throwsA(isA<FileSystemException>()));
    expect(c.groups, [old]);
  });

  test('קובץ קבוצות פגום או חלקי אינו שובר את הטעינה', () async {
    final prefs = Directory(p.join(tempDir.path, 'prefs'))..createSync();
    File(p.join(prefs.path, 'plugin_groups.json')).writeAsStringSync(
      '{"groups":[{"name":"ok","ids":["a",1]},{"name":"","ids":[]},5]}',
    );

    final groups =
        await PluginGroupsStore(p.join(tempDir.path, 'prefs')).load();

    expect(groups.single.name, 'ok');
    expect(groups.single.ids, ['a']);
  });

  test('שמירות ומחיקות חופפות שומרות את כל השינויים לפי סדרם', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    final first = c.saveSelectionAsGroup('first');
    c.clearSelection();
    c.toggleSelected(c.byId('b')!);
    final second = c.saveSelectionAsGroup('second');
    await Future.wait([first, second]);

    expect(c.groups.map((g) => g.name), ['first', 'second']);
    expect(c.groups.map((g) => g.ids), [
      ['a'],
      ['b']
    ]);
    final store = PluginGroupsStore(p.join(tempDir.path, 'prefs'));
    expect((await store.load()).map((g) => g.name), ['first', 'second']);
    final groups = [...c.groups];
    await Future.wait(groups.map(c.deleteGroup));
    expect(c.groups, isEmpty);
    expect(await store.load(), isEmpty);
  });

  test('מחיקה אחרי החלפת קבוצה באותו שם מסירה גם את הגרסה החדשה', () async {
    final c = await loaded();
    c.toggleSelected(c.byId('a')!);
    await c.saveSelectionAsGroup('Group');
    final previous = c.groups.single;
    c.clearSelection();
    c.toggleSelected(c.byId('b')!);

    final save = c.saveSelectionAsGroup('group');
    final deletion = c.deleteGroup(previous);
    await Future.wait([save, deletion]);

    expect(c.groups, isEmpty);
    expect(
        await PluginGroupsStore(p.join(tempDir.path, 'prefs')).load(), isEmpty);
  });

  test('כשל כתיבה אינו תוקע את השמירה הבאה', () async {
    final prefs = p.join(tempDir.path, 'not-a-directory');
    final blocked = File(prefs)..writeAsStringSync('unchanged');
    final c = PluginsModuleController(
      mirrorRootDir: p.join(tempDir.path, 'mirror'),
      prefsDir: prefs,
    )..plugins = [plugin('a', 'א')];
    addTearDown(c.dispose);
    c.selectPlugins(c.plugins);
    await expectLater(
      c.saveSelectionAsGroup('first'),
      throwsA(isA<FileSystemException>()),
    );
    blocked.deleteSync();
    expect(await c.saveSelectionAsGroup('second'), isTrue);
    expect(c.groups.single.name, 'second');
    expect((await PluginGroupsStore(prefs).load()).single.name, 'second');
  });
}
