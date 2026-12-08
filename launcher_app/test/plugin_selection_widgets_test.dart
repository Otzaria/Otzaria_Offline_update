import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/screens/plugins/plugin_selection_bar.dart';
import 'package:launcher_app/src/screens/plugins/plugin_store_card.dart';
import 'package:launcher_app/src/screens/plugins/plugins_screen.dart';
import 'package:launcher_app/src/services/plugin_groups_store.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:plugins_manager/plugins_manager.dart';

import 'test_harness.dart';

StorePlugin _plugin(String id, {bool service = false, bool direct = true}) =>
    StorePlugin.fromApi({
      'id': id,
      'name': 'Plugin $id',
      'version': '1.0.0',
      'status': 'stable',
      'supportsDirectInstall': direct,
      'hasService': service,
    }, 'https://otzaria.org')
        .copyWith(manifestId: id);

class _Controller extends PluginsModuleController {
  _Controller({bool readOnly = false})
      : super(mirrorRootDir: 'unused', groupsReadOnly: readOnly);

  List<StorePlugin>? targets;

  @override
  Future<PluginUpdateAllOutcome?> updateAll(List<StorePlugin> targets) async {
    this.targets = targets;
    return null;
  }
}

void main() {
  late _Controller controller;
  setUp(() {
    controller = _Controller()
      ..status = PluginsModuleStatus.ready
      ..plugins = [_plugin('a'), _plugin('b')];
  });
  tearDown(() => controller.dispose());

  Future<void> open(WidgetTester tester,
      {AppLanguage language = AppLanguage.hebrew, double scale = 1}) async {
    await pumpScreen(
      tester,
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: PluginsScreen(controller: controller),
        ),
      ),
      language: language,
      size: const Size(760, 1200),
    );
    await tester.pumpAndSettle();
  }

  for (final language in AppLanguage.values) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('selection actions fit ${language.name} at $scale',
          (tester) async {
        controller.selectPlugins(controller.plugins);
        await open(tester, language: language, scale: scale);
        expect(tester.takeException(), isNull);
        for (final label in [
          stringsOf(language).plugins.installSelectedButton,
          stringsOf(language).plugins.saveGroupButton,
          stringsOf(language).plugins.selectAllShownButton,
          stringsOf(language).plugins.clearSelectionButton,
        ]) {
          final rect = tester.getRect(find.text(label));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(760));
        }
      });
    }
  }

  testWidgets('long saved group names keep the delete action in the window',
      (tester) async {
    final name = List.filled(20, 'קבוצה ארוכה').join(' ');
    controller.groups = [
      PluginGroup(name: name, ids: const ['a'])
    ];
    await open(tester);
    expect(tester.takeException(), isNull);
    final button = find.byTooltip(stringsOf().plugins.deleteGroupTooltip(name));
    final rect = tester.getRect(button);
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(760));
  });

  testWidgets('checkbox selects without opening the plugin detail',
      (tester) async {
    await open(tester);
    final box = find.descendant(
      of: find.widgetWithText(PluginStoreCard, 'Plugin a'),
      matching: find.byType(Checkbox),
    );
    await tester.tap(box);
    await tester.pumpAndSettle();
    expect(controller.selectedCount, 1);
    expect(find.byType(PluginSelectionBar), findsOneWidget);
    expect(find.byType(PluginStoreCard), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('bulk selection skips installed and save-only plugins',
      (tester) async {
    controller
      ..plugins = [
        _plugin('new'),
        _plugin('update'),
        _plugin('installed'),
        _plugin('save', direct: false),
        _plugin('service', service: true),
      ]
      ..installed = {'update': '0.9.0', 'installed': '1.0.0'};
    controller.selectPlugins(controller.plugins);
    await pumpScreen(tester, PluginsScreen(controller: controller));
    await tester.pumpAndSettle();
    final bar =
        tester.widget<PluginSelectionBar>(find.byType(PluginSelectionBar));
    expect(bar.installable, 3);
    expect(bar.skipped, 2);
    await tester.tap(find.widgetWithText(
        ActionButton, stringsOf().plugins.installSelectedButton));
    await tester.pump();
    expect(controller.targets!.map((p) => p.id), ['new', 'update', 'service']);
  });

  testWidgets('locked drive groups remain selectable but cannot be changed',
      (tester) async {
    controller.dispose();
    controller = _Controller(readOnly: true)
      ..status = PluginsModuleStatus.ready
      ..plugins = [_plugin('a'), _plugin('b')]
      ..groups = const [
        PluginGroup(name: 'locked', ids: ['b'])
      ];
    controller.selectPlugins([controller.plugins.first]);
    await open(tester);
    final t = stringsOf().plugins;
    expect(
      tester
          .widget<ActionButton>(
              find.widgetWithText(ActionButton, t.saveGroupButton))
          .onPressed,
      isNull,
    );
    final deletion = find.byWidgetPredicate((w) =>
        w is AppIconButton && w.tooltip == t.deleteGroupTooltip('locked'));
    expect(tester.widget<AppIconButton>(deletion).onPressed, isNull);
    await tester.tap(find.text(t.groupChipLabel('locked', 1)));
    await tester.pumpAndSettle();
    expect(controller.selectedPlugins.map((p) => p.id), ['b']);
  });

  testWidgets('group dialog validates an empty name and returns a trimmed name',
      (tester) async {
    controller.selectPlugins(controller.plugins);
    await open(tester);
    final t = stringsOf().plugins;
    await tester.tap(find.text(t.saveGroupButton));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    await tester.tap(find.text(t.saveGroupConfirm));
    await tester.pumpAndSettle();
    expect(find.text(t.groupNameRequired), findsOneWidget);
    await tester.enterText(
        find.descendant(
            of: find.byType(AppDialog), matching: find.byType(TextField)),
        '  Group  ');
    await tester.tap(find.text(t.saveGroupConfirm));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(controller.groups.single.name, 'Group');
    expect(tester.takeException(), isNull);
  });
}
