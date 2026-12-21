import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/widgets/rtl_text_field.dart';

import 'test_harness.dart';

/// מעבר בחצים על טקסט מעורב עברית-לטינית (issue #419): כל לחיצה מזיזה את הסמן
/// לכיוון החץ, אל מקום שעוד לא היה בו, והמעבר מסתיים בשני קצות הטקסט.
void main() {
  Future<EditableTextState> fieldAtStart(
    WidgetTester tester,
    String value, {
    required bool multiline,
    double? width,
  }) async {
    final controller = TextEditingController(text: value);
    addTearDown(controller.dispose);
    await tester.pumpWidget(wrap(Scaffold(
      body: SizedBox(
        width: width,
        child: RtlTextField(
          controller: controller,
          maxLines: multiline ? 8 : 1,
        ),
      ),
    )));
    await tester.tap(find.byType(RtlTextField));
    await tester.pump();
    controller.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    return tester.state<EditableTextState>(find.byType(EditableText));
  }

  // עם Shift משתמשים ב-affinity השמור, כי extent של בחירה פתוחה נצמד לטקסט.
  Offset caretSpot(EditableTextState editable) {
    final selection = editable.textEditingValue.selection;
    final rect = editable.renderEditable.getLocalRectForCaret(TextPosition(
      offset: selection.extentOffset,
      affinity: selection.affinity,
    ));
    return Offset(rect.left.roundToDouble(), rect.top.roundToDouble());
  }

  Future<int> walk(
    WidgetTester tester,
    EditableTextState editable,
    LogicalKeyboardKey key,
    List<LogicalKeyboardKey> modifiers,
  ) async {
    final toLeft = key == LogicalKeyboardKey.arrowLeft;
    final visited = [caretSpot(editable)];
    final limit = 2 * editable.textEditingValue.text.length + 2;
    for (var press = 1; press <= limit; press++) {
      for (final modifier in modifiers) {
        await tester.sendKeyDownEvent(modifier);
      }
      await tester.sendKeyEvent(key);
      for (final modifier in modifiers.reversed) {
        await tester.sendKeyUpEvent(modifier);
      }
      await tester.pump();
      final selection = editable.textEditingValue.selection;
      expect(
        CharacterBoundary(editable.textEditingValue.text)
            .getLeadingTextBoundaryAt(selection.extentOffset),
        selection.extentOffset,
        reason: 'הסמן חייב להישאר בגבול גרפמה',
      );
      final spot = caretSpot(editable);
      final last = visited.last;
      if (spot == last) return press - 1;
      expect(visited, isNot(contains(spot)),
          reason: 'לחיצה $press החזירה את הסמן למקום שכבר עבר בו');
      if (spot.dy == last.dy) {
        expect(toLeft ? spot.dx < last.dx : spot.dx > last.dx, isTrue,
            reason: 'לחיצה $press הזיזה את הסמן הפוך לכיוון החץ');
      }
      visited.add(spot);
    }
    fail('הסמן לא נעצר אחרי $limit לחיצות');
  }

  for (final (name, value, multiline, width)
      in <(String, String, bool, double?)>[
    ('מילה באנגלית בטקסט עברי', 'אב hello גד', false, null),
    ('תג לטיני בטקסט עברי', 'אב <b>גד</b>', false, null),
    ('מספר בטקסט עברי', 'שגיאה 123 בעת שליחה', false, null),
    ('מספר עם סימן אחריו', 'שגיאה 5% בעת שליחה', false, null),
    ('שדה רב-שורתי', 'אב hello גד\nשלום <b>עולם</b>', true, null),
    ('שורה ריקה ושורה שמתחילה בלטינית', 'אבג\n\nhello דה', true, null),
    (
      'גלישת שורות בעברית',
      'אבגדה וזחטי כלמנס עפקצר שתאבג דהוזח טיכלמ נסעפצ',
      true,
      160,
    ),
    ('שורה אחרונה ריקה', 'אבג דהו\n', true, null),
    ('שורה אחרונה ריקה אחרי לטינית', 'אב abc\n', true, null),
  ]) {
    for (final shift in [false, true]) {
      testWidgets('$name: חצים${shift ? ' עם Shift' : ''} עוברים בלי להיתקע',
          (tester) async {
        final editable = await fieldAtStart(
          tester,
          value,
          multiline: multiline,
          width: width,
        );
        final length = editable.textEditingValue.text.length;
        final modifiers = [if (shift) LogicalKeyboardKey.shiftLeft];

        await walk(tester, editable, LogicalKeyboardKey.arrowLeft, modifiers);
        final selection = editable.textEditingValue.selection;
        expect(selection.extentOffset, length);
        expect(selection.baseOffset, shift ? 0 : length);

        await walk(tester, editable, LogicalKeyboardKey.arrowRight, modifiers);
        expect(
          editable.textEditingValue.selection,
          const TextSelection.collapsed(offset: 0),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
    }
  }
}
