import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/screens/plugins/plugin_download_filter_page.dart';
import 'package:launcher_app/src/screens/store_kit/store_kit.dart'
    show StoreCategoryChip;
import 'package:launcher_app/src/widgets/ui_snack.dart' show navigatorKey;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:plugins_manager/plugins_manager.dart';

import 'test_harness.dart';

class _FakeController extends PluginsModuleController {
  _FakeController(this.onSelection) : super(mirrorRootDir: 'unused-mirror');

  FutureOr<PluginSelectionSnapshot> Function() onSelection;
  PluginFilterImpact impact = const PluginFilterImpact([]);
  Object? applyError;
  String? blocked;
  final applied = <PluginDownloadFilter>[];
  final impactAsked = <PluginDownloadFilter>[];
  final confirmed = <Set<String>?>[];
  List<StorePlugin> onDrive = const [];

  @override
  List<StorePlugin> get plugins => onDrive;

  @override
  Future<PluginSelectionSnapshot> fetchSelection() async => onSelection();

  @override
  Future<PluginFilterImpact> downloadFilterImpact(
    PluginDownloadFilter next,
  ) async {
    impactAsked.add(next);
    return impact;
  }

  @override
  Future<PluginFilterImpact> applyDownloadFilter(
    PluginDownloadFilter next, {
    Set<String>? confirmedRemovals,
  }) async {
    confirmed.add(confirmedRemovals);
    if (applyError != null) throw applyError!;
    applied.add(next);
    return impact;
  }

  @override
  String? get filterChangeBlockedReason => blocked;
}

StorePlugin _plugin(
  String id,
  String name,
  List<String> categories, {
  String description = '',
}) =>
    StorePlugin.fromApi({
      'id': id,
      'name': name,
      'status': 'stable',
      'version': '1.0.0',
      'shortDescription': description,
    }, 'https://otzaria.org')
        .copyWith(categorySlugs: categories);

PluginSelectionSnapshot _snapshot({
  PluginDownloadFilter filter = PluginDownloadFilter.none,
}) =>
    PluginSelectionSnapshot(
      plugins: [
        _plugin('a', 'Alpha', ['tools'], description: 'first'),
        _plugin('b', 'Beta', ['tools', 'fun']),
        _plugin('c', 'Gamma', ['fun'], description: 'third'),
      ],
      categories: const [
        PluginStoreCategory(slug: 'tools', name: 'Tools'),
        PluginStoreCategory(slug: 'fun', name: 'Fun'),
      ],
      filter: filter,
      onDrive: const {},
    );

void main() {
  late _FakeController controller;
  var done = 0;
  final t = stringsOf().pluginFilter;

  setUp(() {
    done = 0;
    controller = _FakeController(() => _snapshot());
  });
  tearDown(() {
    controller.dispose();
    AppL10n.use(AppLanguage.hebrew);
  });

  Future<void> open(WidgetTester tester, {bool readOnly = false}) async {
    useViewSize(tester, const Size(1400, 2800));
    AppL10n.use(AppLanguage.hebrew);
    await tester.pumpWidget(
      wrap(
        PluginDownloadFilterPage(
          key: UniqueKey(),
          controller: controller,
          readOnly: readOnly,
          onDone: () => done++,
        ),
        navigatorKey: navigatorKey,
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder box(String id) => find.descendant(
        of: find.byKey(ValueKey('pluginFilter.plugin.$id')),
        matching: find.byType(Checkbox),
      );
  bool checked(WidgetTester tester, String id) =>
      tester.widget<Checkbox>(box(id)).value!;
  Finder categoryBox(String slug) => find.descendant(
        of: find.byKey(ValueKey('pluginFilter.category.$slug')),
        matching: find.byType(Checkbox),
      );
  Future<void> flushSnack(WidgetTester tester) =>
      tester.pump(const Duration(seconds: 10));

  testWidgets('בלי רשת: מצב לא מקוון ובלי רשימת בחירה, ו"נסה שוב" טוען', (
    tester,
  ) async {
    controller.onSelection = () => throw Exception('boom');
    await open(tester);

    expect(find.text(t.offlineTitle), findsOneWidget);
    expect(find.text(t.offlineBody), findsOneWidget);
    expect(find.text(t.errorDetails('Exception: boom')), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(find.text(t.save), findsNothing);

    controller.onSelection = () => _snapshot();
    await tester.tap(find.text(t.retry));
    await tester.pumpAndSettle();
    expect(find.text(t.offlineTitle), findsNothing);
    expect(box('a'), findsOneWidget);
  });

  testWidgets('כשל שאינו רשת: כותרת שגיאת טעינה ולא הודעת "לא מקוון"', (
    tester,
  ) async {
    controller.onSelection = () => throw StateError('x');
    await open(tester);
    expect(find.text(t.loadFailedTitle), findsOneWidget);
    expect(find.text(t.offlineBody), findsNothing);
  });

  testWidgets('שבת: מוצגת הודעת האתר ולא פרטי השגיאה', (tester) async {
    controller.onSelection =
        () => throw const PluginStoreShabbatException('סגור לשבת');
    await open(tester);
    expect(find.text('סגור לשבת'), findsOneWidget);
    expect(find.textContaining('PluginStoreShabbatException'), findsNothing);
  });

  testWidgets('בלי סינון פעיל הכול מסומן', (tester) async {
    await open(tester);
    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      true,
      true
    ]);
    expect(find.text(t.newBadge), findsNothing);
    expect(find.text(t.clearFilter), findsNothing);
    expect(find.text(t.selectedSummary(3, 3)), findsOneWidget);
  });

  testWidgets('סינון פעיל: מסומן רק מה שהוחלט, והחדש מסומן "חדש"', (
    tester,
  ) async {
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(
            decisions: {'a': true, 'b': false},
          ),
        );
    await open(tester);

    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      false,
      false
    ]);
    expect(find.text(t.newBadge), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('pluginFilter.plugin.c')),
        matching: find.text(t.newBadge),
      ),
      findsOneWidget,
    );
    expect(find.text(t.clearFilter), findsOneWidget);
    expect(find.text(t.selectedSummary(1, 3)), findsOneWidget);
  });

  testWidgets('ביטול סימון קטגוריה מבטל את תוספיה, וסימון מחזיר', (
    tester,
  ) async {
    await open(tester);

    await tester.tap(categoryBox('fun'));
    await tester.pump();
    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      false,
      false
    ]);

    await tester.tap(categoryBox('fun'));
    await tester.pump();
    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      true,
      true
    ]);
  });

  testWidgets('"בחר את המוצגים" ו"נקה את המוצגים" פועלים רק על מה שמוצג', (
    tester,
  ) async {
    await open(tester);

    await tester.enterText(find.byType(TextField), 'beta');
    await tester.pump();
    expect(box('a'), findsNothing);
    await tester.tap(find.text(t.clearShown));
    await tester.pump();

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      false,
      true
    ]);

    await tester.tap(find.widgetWithText(StoreCategoryChip, 'Tools'));
    await tester.pump();
    expect(box('c'), findsNothing);
    await tester.tap(find.text(t.clearShown));
    await tester.pump();
    await tester.tap(find.text(t.selectShown));
    await tester.pump();
    await tester.tap(find.widgetWithText(StoreCategoryChip, t.allPlugins));
    await tester.pump();
    expect([
      for (final id in ['a', 'b', 'c']) checked(tester, id)
    ], [
      true,
      true,
      true
    ]);
  });

  testWidgets('חיפוש בלי תוצאות מציג "אין תוצאות"', (tester) async {
    await open(tester);
    await tester.enterText(find.byType(TextField), 'zzz');
    await tester.pump();
    expect(find.text(t.noResults), findsOneWidget);
    expect(find.byType(Checkbox), findsWidgets);
    expect(box('a'), findsNothing);
  });

  testWidgets('שמירה עם הסרות: דיאלוג אישור, ואז הסינון המצופה נשמר', (
    tester,
  ) async {
    controller.impact = const PluginFilterImpact([
      (id: 'b', name: 'Beta', bytes: 2048),
    ]);
    await open(tester);
    await tester.tap(box('b'));
    await tester.pump();

    await tester.tap(find.text(t.save));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(t.confirmDeleteTitle(1)), findsOneWidget);
    expect(controller.applied, isEmpty);

    await tester.tap(find.text(t.confirmDeleteButton));
    await tester.pumpAndSettle();

    expect(controller.applied, hasLength(1));
    final saved = controller.applied.single;
    expect(saved.decisions, {'a': true, 'b': false, 'c': true});
    expect(saved.excludedCategories, isEmpty);
    expect(saved.isActive, isTrue);
    expect(controller.confirmed.single, {'b'});
    expect(done, 1);
    expect(find.text(t.saved), findsOneWidget);
    await flushSnack(tester);
  });

  testWidgets('ביטול בדיאלוג האישור לא שומר ולא חוזר', (tester) async {
    controller.impact = const PluginFilterImpact([
      (id: 'b', name: 'Beta', bytes: 10),
    ]);
    await open(tester);
    await tester.tap(box('b'));
    await tester.pump();
    await tester.tap(find.text(t.save));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text(stringsOf().common.cancel));
    await tester.pumpAndSettle();

    expect(controller.applied, isEmpty);
    expect(done, 0);
    expect(find.text(t.save), findsOneWidget);
  });

  testWidgets('קטגוריה מוחרגת נשמרת, ובחירת הכול נותנת סינון לא פעיל', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(categoryBox('fun'));
    await tester.pump();
    await tester.tap(find.text(t.save));
    await tester.pumpAndSettle();
    expect(controller.applied.single.excludedCategories, {'fun'});
    await flushSnack(tester);

    expect(controller.confirmed.single, isEmpty);
  });

  testWidgets('בחירת הכול מכבה את הסינון גם כשקטגוריה הוחרגה', (tester) async {
    await open(tester);
    await tester.tap(categoryBox('fun'));
    await tester.pump();
    await tester.tap(find.text(t.selectShown));
    await tester.pump();
    expect(tester.widget<Checkbox>(categoryBox('fun')).value, isTrue);
    await tester.tap(find.text(t.save));
    await tester.pumpAndSettle();

    final saved = controller.applied.single;
    expect(saved.isActive, isFalse);
    expect(saved.excludedCategories, isEmpty);
    expect(find.text(t.savedFilterOff), findsOneWidget);
    await flushSnack(tester);
  });

  testWidgets('תוסף שבכונן ואינו ברשימה החיה נשמר, והחלטות ישנות נשמרות', (
    tester,
  ) async {
    controller.onDrive = [_plugin('d', 'Delta', [])];
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(
            decisions: {'a': true, 'b': false, 'c': false, 'gone': false},
          ),
        );
    await open(tester);
    await tester.tap(find.text(t.save));
    await tester.pumpAndSettle();

    final saved = controller.applied.single;
    expect(saved.decisions['d'], isTrue);
    expect(saved.decisions['gone'], isFalse);
    expect(saved.decisions['b'], isFalse);
    await flushSnack(tester);
  });

  testWidgets('"בטל סינון" מסמן הכול ושומר', (tester) async {
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(decisions: {'a': false}),
        );
    await open(tester);
    await tester.tap(find.text(t.clearFilter));
    await tester.pumpAndSettle();

    expect(controller.applied.single.isActive, isFalse);
    expect(controller.applied.single.decisions.values, everyElement(isTrue));
    expect(done, 1);
    await flushSnack(tester);
  });

  testWidgets('קטגוריה מוחרגת שאין לה תוספים חיים נשמרת', (tester) async {
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(
            decisions: {'a': true, 'b': true, 'c': true},
            excludedCategories: {'ghost'},
          ),
        );
    await open(tester);
    await tester.tap(box('b'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pump();
    await tester.tap(find.text(t.selectShown));
    await tester.pump();
    await tester.tap(find.text(t.save));
    await tester.pumpAndSettle();

    expect(controller.applied.single.excludedCategories, {'ghost'});
    await flushSnack(tester);
  });

  testWidgets('"בטל סינון" ואז ביטול בדיאלוג המחיקה משחזר את הבחירה', (
    tester,
  ) async {
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(
            decisions: {'a': false, 'b': true, 'c': true},
            excludedCategories: {'fun'},
          ),
        );
    controller.impact = const PluginFilterImpact([
      (id: 'b', name: 'Beta', bytes: 10),
    ]);
    await open(tester);
    expect(checked(tester, 'a'), isFalse);

    await tester.tap(find.text(t.clearFilter));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text(stringsOf().common.cancel));
    await tester.pumpAndSettle();

    expect(controller.applied, isEmpty);
    expect(checked(tester, 'a'), isFalse);
    expect(tester.widget<Checkbox>(categoryBox('fun')).value, isFalse);
  });

  testWidgets('"בטל סינון" חסום: הבחירה נשארת כפי שהייתה', (tester) async {
    controller.onSelection = () => _snapshot(
          filter: const PluginDownloadFilter(decisions: {'a': false}),
        );
    controller.blocked = t.busy;
    await open(tester);
    await tester.tap(find.text(t.clearFilter));
    await tester.pump();

    expect(find.text(t.busy), findsOneWidget);
    expect(checked(tester, 'a'), isFalse);
    expect(controller.applied, isEmpty);
    await flushSnack(tester);
  });

  testWidgets('פעולה אחרת אוחזת במראה: הודעה ואין שמירה', (tester) async {
    controller.blocked = t.busy;
    await open(tester);
    await tester.tap(find.text(t.save));
    await tester.pump();

    expect(find.text(t.busy), findsOneWidget);
    expect(controller.impactAsked, isEmpty);
    expect(controller.applied, isEmpty);
    await flushSnack(tester);
  });

  testWidgets('כשל בשמירה מוצג בהודעה, והדף נשאר', (tester) async {
    controller.applyError = StateError('disk');
    await open(tester);
    await tester.tap(find.text(t.save));
    await tester.pumpAndSettle();

    expect(find.text(t.saveFailed('Bad state: disk')), findsOneWidget);
    expect(done, 0);
    await flushSnack(tester);
  });

  testWidgets('כונן מוגן מכתיבה: השמירה מושבתת', (tester) async {
    await open(tester, readOnly: true);
    await tester.tap(find.text(t.save), warnIfMissed: false);
    await tester.pump();
    expect(controller.impactAsked, isEmpty);
    expect(controller.applied, isEmpty);
  });
}
