import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/screens/home/home_page.dart';
import 'package:launcher_app/src/screens/home/home_view_model.dart';
import 'package:launcher_app/src/shell/shell_keys.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';

import 'home_fixtures.dart';
import 'test_harness.dart';

void main() {
  Future<void> show(
    WidgetTester tester, {
    AppLanguage language = AppLanguage.hebrew,
    Size size = const Size(1000, 1200),
    double scale = 1,
    String scenario = 'uptodate',
    bool available = true,
    bool running = false,
    bool cancelling = false,
    bool canCancel = false,
    HomeActions actions = const HomeActions(),
  }) =>
      pumpScreen(
        tester,
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
            ),
            child: HomePage(
              model: HomeViewModel(
                guidance: homeScenario(scenario).guidance,
                showSynchronizeAll: true,
                canSynchronizeAll: available,
                synchronizingAll: running,
                synchronizationCancelling: cancelling,
                canCancelSynchronization: canCancel,
              ),
              actions: actions,
            ),
          ),
        ),
        language: language,
        size: size,
      );

  Finder tooltipOf() => find.byKey(ShellKeys.synchronizeAllTooltip);

  Future<void> reveal(WidgetTester tester, Key key) async {
    await tester.scrollUntilVisible(
      find.byKey(key),
      180,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(key).hitTestable(), findsOneWidget);
  }

  for (final language in AppLanguage.values) {
    for (final width in [360.0, 1000.0]) {
      for (final scale in [1.0, 1.3]) {
        testWidgets(
            'visible sync disclosure and action: $language $width $scale',
            (tester) async {
          var starts = 0;
          var ordinaryDownloads = 0;
          try {
            await show(
              tester,
              language: language,
              size: Size(width, 900),
              scale: scale,
              actions: HomeActions(
                onSynchronizeAll: () => starts++,
                onDownload: () => ordinaryDownloads++,
              ),
            );
            final g = stringsOf(language).guide;
            await reveal(tester, ShellKeys.synchronizeAll);
            expect(find.text(g.synchronizeAllTitle), findsNothing);
            expect(find.text(g.synchronizeAllBody), findsNothing);
            expect(find.byKey(ShellKeys.synchronizeAllTooltip), findsOneWidget);
            expect(find.text(g.synchronizeAllButton), findsOneWidget);
            expect(
              tester.widget<Tooltip>(tooltipOf()).message,
              '${g.synchronizeAllTitle}\n${g.synchronizeAllBody}',
            );
            expect(
              Directionality.of(
                tester.element(find.byKey(ShellKeys.synchronizeAllTooltip)),
              ),
              language == AppLanguage.hebrew
                  ? TextDirection.rtl
                  : TextDirection.ltr,
            );
            final rect = tester.getRect(find.byKey(ShellKeys.synchronizeAll));
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(width));
            await tester.tap(find.byKey(ShellKeys.synchronizeAll));
            expect(starts, 1);
            expect(ordinaryDownloads, 0);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
          }
        });
      }
    }

    testWidgets('welcome keeps the same explicit sync action: $language',
        (tester) async {
      var calls = 0;
      try {
        await show(
          tester,
          language: language,
          scenario: 'first',
          actions: HomeActions(onSynchronizeAll: () => calls++),
        );
        await reveal(tester, ShellKeys.synchronizeAll);
        expect(find.text(stringsOf(language).guide.synchronizeAllBody),
            findsNothing);
        await tester.tap(find.byKey(ShellKeys.synchronizeAll));
        expect(calls, 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  testWidgets('read-only drive hides the sync button', (tester) async {
    try {
      await show(tester, scenario: 'readonly');
      expect(find.byKey(ShellKeys.synchronizeAll), findsNothing);
      expect(find.byKey(ShellKeys.synchronizeAllTooltip), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('unavailable sync remains disabled', (tester) async {
    var calls = 0;
    try {
      await show(
        tester,
        available: false,
        actions: HomeActions(onSynchronizeAll: () => calls++),
      );
      await reveal(tester, ShellKeys.synchronizeAll);
      final button =
          tester.widget<ActionButton>(find.byKey(ShellKeys.synchronizeAll));
      expect(button.onPressed, isNull);
      await tester.tap(find.byKey(ShellKeys.synchronizeAll));
      expect(calls, 0);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('running sync exposes cancellation and cannot start again',
      (tester) async {
    var starts = 0;
    var cancels = 0;
    final actions = HomeActions(
      onSynchronizeAll: () => starts++,
      onCancelSynchronization: () => cancels++,
    );
    try {
      await show(
        tester,
        available: false,
        running: true,
        canCancel: true,
        actions: actions,
      );
      await reveal(tester, ShellKeys.cancelSynchronization);
      expect(find.byKey(ShellKeys.synchronizeAll), findsNothing);
      await tester.tap(find.byKey(ShellKeys.cancelSynchronization));
      expect(cancels, 1);
      expect(starts, 0);

      await show(
        tester,
        available: false,
        running: true,
        cancelling: true,
        actions: actions,
      );
      await reveal(tester, ShellKeys.cancelSynchronization);
      expect(
        tester.widget<Tooltip>(tooltipOf()).message,
        contains(stringsOf().guide.synchronizeAllCancelling),
      );
      final button = tester
          .widget<ActionButton>(find.byKey(ShellKeys.cancelSynchronization));
      expect(button.onPressed, isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
