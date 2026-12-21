import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/widgets/rtl_text_field.dart';

import 'test_harness.dart';

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  Widget host(RtlTextField field) => wrap(
        Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(width: 400, child: field),
          ),
        ),
      );

  RenderEditable renderEditable(WidgetTester tester) =>
      tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;

  TextEditingController rawController(WidgetTester tester) =>
      tester.widget<EditableText>(find.byType(EditableText)).controller;

  group('תפריט ההקשר', () {
    testWidgets('שדה חד-שורתי שומר על תפריט ברירת המחדל', (tester) async {
      final controller = TextEditingController(text: 'אבג');
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, focusNode: focus)),
      );
      focus.requestFocus();
      await tester.pump();
      controller.selection =
          const TextSelection(baseOffset: 0, extentOffset: 3);
      await tester.pump();

      tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
      await tester.pump();

      expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
      expect(find.byType(DesktopTextSelectionToolbarButton), findsWidgets);
    }, variant: windows);
  });

  group('שדה רב-שורתי: \\r לעולם לא דולף החוצה', () {
    testWidgets('Enter טרי: onChanged ו-controller נשארים נקיים', (
      tester,
    ) async {
      final controller = TextEditingController();
      final changes = <String>[];
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(
          RtlTextField(
            controller: controller,
            maxLines: 4,
            onChanged: changes.add,
          ),
        ),
      );
      await tester.tap(find.byType(TextField));
      await tester.pump();

      await tester.enterText(find.byType(TextField), 'אבג\nדהו');
      await tester.pump();

      expect(controller.text, 'אבג\nדהו');
      expect(changes.last, 'אבג\nדהו');
    });

    testWidgets('טקסט קיים עם \\n נטען בלי להפעיל מאזינים באמצע build', (
      tester,
    ) async {
      final controller = TextEditingController(text: 'שורה א\nשורה ב');
      var notifications = 0;
      controller.addListener(() => notifications++);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 4)),
      );
      await tester.pump();

      expect(controller.text, 'שורה א\nשורה ב');
      expect(notifications, 0);
    });

    testWidgets('\\r שכבר היה בטקסט מנוקה בעריכה הראשונה', (tester) async {
      final controller = TextEditingController(text: 'שורה א\rשורה ב');
      final changes = <String>[];
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(
          RtlTextField(
            controller: controller,
            maxLines: 4,
            onChanged: changes.add,
          ),
        ),
      );
      await tester.tap(find.byType(TextField));
      await tester.pump();

      await tester.enterText(find.byType(TextField), 'שורה א\rשורה בג');
      await tester.pump();

      expect(controller.text, 'שורה א\nשורה בג');
      expect(changes.last, 'שורה א\nשורה בג');
    });

    testWidgets('כתיבה חיצונית ל-controller נשארת מסונכרנת', (tester) async {
      final controller = TextEditingController(text: 'שורה א\nשורה ב');
      final changes = <String>[];
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(
          RtlTextField(
            controller: controller,
            maxLines: 4,
            onChanged: changes.add,
          ),
        ),
      );
      await tester.pump();

      controller.text = 'חדש\nטקסט לגמרי';
      controller.selection = const TextSelection.collapsed(offset: 4);
      await tester.pump();

      expect(controller.text, 'חדש\nטקסט לגמרי');
      expect(controller.selection, const TextSelection.collapsed(offset: 4));

      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'חדש\nטקסט לגמרי שונה');
      await tester.pump();

      expect(controller.text, 'חדש\nטקסט לגמרי שונה');
      expect(changes.last, 'חדש\nטקסט לגמרי שונה');
    });

    testWidgets('מעבר בין חד-שורתי לרב-שורתי בונה את העקיפה מחדש', (
      tester,
    ) async {
      final controller = TextEditingController(text: 'אב\nגד');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 4)),
      );
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 1)),
      );
      await tester.pump();
      expect(rawController(tester), same(controller));

      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 4)),
      );
      await tester.pump();
      expect(rawController(tester), isNot(same(controller)));
      expect(controller.text, 'אב\nגד');
    });

    testWidgets('מגבלת אורך סופרת שבירת שורה כתו אחד', (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 4, maxLength: 3)),
      );
      await tester.tap(find.byType(TextField));
      await tester.pump();

      await tester.enterText(find.byType(TextField), 'אב\nגד');
      await tester.pump();

      expect(controller.text, 'אב\n');
    });
  });

  group('בחירה והעתקה בשדה רב-שורתי', () {
    const text = 'אבגדה\nוזחטיכלמנ';

    Future<TextEditingController> focused(WidgetTester tester) async {
      final controller = TextEditingController(text: text);
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        host(
          RtlTextField(controller: controller, focusNode: focus, maxLines: 4),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      controller.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      return controller;
    }

    Future<void> selectSevenForward(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      for (var i = 0; i < 7; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
    }

    testWidgets('Shift+חץ חוצה שבירת שורה ומעדכן את ה-controller מיד', (
      tester,
    ) async {
      final controller = await focused(tester);

      await selectSevenForward(tester);

      expect(
        controller.selection,
        const TextSelection(baseOffset: 0, extentOffset: 7),
      );
    }, variant: windows);

    testWidgets('Ctrl+C מעתיק טקסט נקי בלי \\r', (tester) async {
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final controller = await focused(tester);
      await selectSevenForward(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(clipboard, 'אבגדה\nו');
      expect(controller.text, text);
    }, variant: windows);

    for (final (label, cut) in [('העתקה', false), ('גזירה', true)]) {
      testWidgets('"$label" בתפריט ההקשר מעתיק טקסט נקי בלי \\r', (
        tester,
      ) async {
        String? clipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        final controller = await focused(tester);
        await selectSevenForward(tester);
        tester
            .state<EditableTextState>(find.byType(EditableText))
            .showToolbar();
        await tester.pump();

        await tester.tap(find.text(label));
        await tester.pump();

        expect(clipboard, 'אבגדה\nו');
        expect(controller.text, cut ? 'זחטיכלמנ' : text);
      }, variant: windows);
    }
  });

  group('לחיצה בקצה שורה משאירה את הסמן בשורה', () {
    /// לחיצת עכבר 20px משמאל לקצה החזותי של [0, lineEnd) בשורה הראשונה.
    Future<double> clickLeftOfFirstLine(
      WidgetTester tester,
      int lineEnd,
    ) async {
      final editable = renderEditable(tester);
      final boxes = editable.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: lineEnd),
      );
      final left = boxes.map((box) => box.left).reduce((a, b) => a < b ? a : b);
      final lineY = (boxes.first.top + boxes.first.bottom) / 2;
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.down(
        editable.localToGlobal(
          Offset((left - 20).clamp(1, double.infinity), lineY),
        ),
      );
      await tester.pump();
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 500));
      return lineY;
    }

    double caretY(WidgetTester tester) => renderEditable(tester)
        .getLocalRectForCaret(rawController(tester).selection.extent)
        .center
        .dy;

    Future<void> typeAtCaret(WidgetTester tester, String char) async {
      final raw = rawController(tester).value;
      final offset = raw.selection.start;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: raw.text.replaceRange(offset, raw.selection.end, char),
          selection: TextSelection.collapsed(offset: offset + char.length),
        ),
      );
      await tester.pump();
    }

    testWidgets('שבירת שורה קשה: הסמן נשאר בסוף השורה הראשונה', (tester) async {
      final controller = TextEditingController(text: 'שורה ראשונה\nשורה שניה');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 6)),
      );

      final lineY = await clickLeftOfFirstLine(tester, 11);

      expect(controller.selection, const TextSelection.collapsed(offset: 11));
      expect(caretY(tester), moreOrLessEquals(lineY, epsilon: 6));
    });

    testWidgets('הקלדה אחרי הלחיצה ממשיכה את השורה ולא פותחת חדשה', (
      tester,
    ) async {
      final controller = TextEditingController(text: 'שורה ראשונה\nשורה שניה');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 6)),
      );

      await clickLeftOfFirstLine(tester, 11);
      await typeAtCaret(tester, 'X');

      expect(controller.text, 'שורה ראשונהX\nשורה שניה');
      expect(controller.selection, const TextSelection.collapsed(offset: 12));
    });

    testWidgets('שורה מעורבת שמסתיימת באנגלית: הסמן נשאר בשורה', (
      tester,
    ) async {
      final controller = TextEditingController(text: 'שורה abc\nשורה שניה');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 6)),
      );

      final lineY = await clickLeftOfFirstLine(tester, 8);
      await typeAtCaret(tester, 'X');

      expect(caretY(tester), moreOrLessEquals(lineY, epsilon: 6));
      expect(controller.text.split('\n'), hasLength(2));
    });

    testWidgets('גלישה רכה: הסמן מצויר בשורה החזותית הראשונה', (tester) async {
      const text = 'אבגדה וזחטי כלמנס עפצקר שתאבג דהוזח טיכלמ';
      final controller = TextEditingController(text: text);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(RtlTextField(controller: controller, maxLines: 6)),
      );
      final editable = renderEditable(tester);
      final firstY = editable
          .getLocalRectForCaret(const TextPosition(offset: 0))
          .center
          .dy;
      var wrapAt = 1;
      while (editable
              .getLocalRectForCaret(TextPosition(offset: wrapAt))
              .center
              .dy <
          firstY + 2) {
        wrapAt++;
      }

      final lineY = await clickLeftOfFirstLine(tester, wrapAt);

      expect(controller.selection.baseOffset, wrapAt);
      expect(caretY(tester), moreOrLessEquals(lineY, epsilon: 6));
    });
  });
}
