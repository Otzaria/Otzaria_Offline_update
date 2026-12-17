// הלשוניות "הרחבות לאוצריא" / "תוספים עצמאיים" והנקודות שליד התוספים.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/screens/plugins/plugin_store_card.dart';
import 'package:launcher_app/src/screens/plugins/plugin_visuals.dart';
import 'package:launcher_app/src/screens/plugins/plugins_screen.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart';
import 'package:plugins_manager/plugins_manager.dart';

import 'test_harness.dart';
import 'test_support.dart';

StorePlugin _plugin(
  String id, {
  bool? verified,
  bool ai = false,
  String version = '1.0.0',
}) =>
    StorePlugin.fromApi({
      'id': id,
      'name': 'תוסף $id',
      'shortDescription': 'תקציר של $id',
      'version': version,
      'status': 'stable',
      'pluginUid': 'uid-$id',
      'downloadUrl': '/api/plugins/$id/download',
      if (verified != null) 'isVerified': verified,
      if (verified != null) 'aiTorahContent': ai,
    }, 'https://otzaria.org');

void main() {
  late Directory tempDir;
  late PluginsModuleController plugins;
  final t = stringsOf().plugins;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('plugin_trust_test');
    await AppLogger.init(tempDir.path);
    plugins = PluginsModuleController(mirrorRootDir: tempDir.path);
  });

  tearDown(() async {
    plugins.dispose();
    AppLogger.resetForTest();
    await deleteTempDir(tempDir);
  });

  final marked = [
    _plugin('v', verified: true, ai: true),
    _plugin('ai', verified: false, ai: true),
    _plugin('plain', verified: false),
  ];

  List<String> ids(List<StorePlugin> list) => [for (final p in list) p.id];

  group('סינון לפי לשונית', () {
    test('נפתח על המאומתים, ו"עדכון הכול" רק בלשונית הפתוחה', () {
      plugins.plugins = marked;
      plugins.installed = const {
        'uid-v': '0.1.0',
        'uid-ai': '0.1.0',
        'uid-plain': '1.0.0',
      };

      expect(plugins.hasSections, isTrue);
      expect(plugins.section, PluginStoreSection.verified);
      expect(ids(plugins.filtered), ['v']);
      expect(ids(plugins.sectionUpdates), ['v']);
      expect(ids(plugins.updatablePlugins), ['v', 'ai']);

      plugins.setSection(PluginStoreSection.independent);
      expect(ids(plugins.filtered), ['ai', 'plain']);
      expect(ids(plugins.sectionUpdates), ['ai']);
    });

    test('קטלוג בלי סימוני אמון — אין לשוניות, הכול מוצג', () {
      plugins.plugins = [_plugin('a'), _plugin('b')];
      expect(plugins.hasSections, isFalse);
      expect(ids(plugins.filtered), ['a', 'b']);
      plugins.setSection(PluginStoreSection.independent);
      expect(ids(plugins.filtered), ['a', 'b']);
    });

    test('חיפוש שמתאים רק ללשונית השנייה נספר, ותגית זרה מתאפסת', () {
      plugins.plugins = marked;
      plugins.setSearch('plain');
      expect(plugins.filtered, isEmpty);
      expect(plugins.matchesInOtherSection, 1);

      plugins.setSearch('');
      plugins.setTagFilter('אין-כזו');
      plugins.setSection(PluginStoreSection.independent);
      expect(plugins.tagFilter, isNull);
    });

    test('קטגוריה שאין בה תוסף בלשונית החדשה מתאפסת', () {
      plugins.plugins = marked;
      plugins.categories = const [
        PluginStoreCategory(slug: 'only-v', name: 'ק', pluginIds: ['v']),
      ];
      plugins.setCategory('only-v');
      expect(ids(plugins.filtered), ['v']);

      plugins.setSection(PluginStoreSection.independent);
      expect(plugins.categoryFilter, isNull);
      expect(plugins.shownCategories, isEmpty);
      expect(ids(plugins.filtered), ['ai', 'plain']);
    });
  });

  group('מסך החנות', () {
    Future<void> seed(WidgetTester tester, List<StorePlugin> catalog) async {
      final store = PluginMirrorStore(tempDir.path);
      await tester.runAsync(() => store.save(PluginCatalog(
            lastSync: DateTime.utc(2026, 12, 1),
            plugins: catalog,
          )));
      await tester.runAsync(plugins.load);
      plugins.installed = const {};
    }

    Finder card(String id) => find.widgetWithText(PluginStoreCard, 'תוסף $id');

    testWidgets('לשוניות, הודעה קבועה, נקודות ומקרא', (tester) async {
      await seed(tester, marked);
      await pumpScreen(tester, PluginsScreen(controller: plugins));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('store.sections')), findsOneWidget);
      expect(find.text(t.sectionVerifiedSubtitle), findsOneWidget);
      expect(find.text(t.independentPluginsNotice), findsNothing);
      expect(card('v'), findsOneWidget);
      expect(card('ai'), findsNothing);
      // מאומת גובר על בינה מלאכותית: נקודה ירוקה בלבד.
      final dot = tester.widget<PluginTrustDot>(find.descendant(
          of: card('v'), matching: find.byType(PluginTrustDot)));
      expect(dot.mark, PluginTrustMark.verified);
      expect(
        find.descendant(
          of: card('v'),
          matching: find.byWidgetPredicate(
            (w) => w is Tooltip && w.message == t.trustVerifiedLabel,
          ),
        ),
        findsOneWidget,
      );
      expect(find.text(t.trustVerifiedLabel), findsOneWidget); // המקרא
      expect(find.text(t.otherSectionUpdates(1)), findsNothing);

      await tester.tap(find.text(t.sectionIndependentTitle).first);
      await tester.pumpAndSettle();

      expect(plugins.section, PluginStoreSection.independent);
      expect(find.text(t.independentPluginsNotice), findsOneWidget);
      expect(card('v'), findsNothing);
      expect(card('ai'), findsOneWidget);
      expect(card('plain'), findsOneWidget);
      expect(
        find.descendant(
            of: card('plain'), matching: find.byType(PluginTrustDot)),
        findsNothing,
      );
      expect(find.bySemanticsLabel(t.trustAiTorahLabel), findsWidgets);
      expect(find.text(t.trustAiTorahLabel), findsOneWidget); // המקרא
      expect(find.text(t.trustVerifiedLabel), findsNothing);
    });

    testWidgets('עדכון בלשונית השנייה מוזכר בלשונית הפתוחה', (tester) async {
      await seed(tester, marked);
      plugins.installed = const {'uid-ai': '0.1.0'};
      await pumpScreen(tester, PluginsScreen(controller: plugins));
      await tester.pumpAndSettle();

      expect(find.text(t.otherSectionUpdates(1)), findsOneWidget);
      expect(find.text(t.updatesAvailable(1)), findsNothing);
    });

    testWidgets('לשונית ריקה מציעה לעבור לאחרת', (tester) async {
      await seed(tester, [_plugin('plain', verified: false)]);
      await pumpScreen(tester, PluginsScreen(controller: plugins));
      await tester.pumpAndSettle();

      expect(find.text(t.sectionEmptyTitle), findsOneWidget);
      await tester
          .tap(find.widgetWithText(ActionButton, t.showInOtherSectionButton));
      await tester.pumpAndSettle();
      expect(card('plain'), findsOneWidget);
    });

    testWidgets('אתר ישן: בלי לשוניות ובלי נקודות, כמו היום', (tester) async {
      await seed(tester, [_plugin('a'), _plugin('b')]);
      await pumpScreen(tester, PluginsScreen(controller: plugins));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('store.sections')), findsNothing);
      expect(find.text(t.sectionVerifiedSubtitle), findsNothing);
      expect(find.byType(PluginTrustDot), findsNothing);
      expect(card('a'), findsOneWidget);
      expect(card('b'), findsOneWidget);
    });
  });
}
