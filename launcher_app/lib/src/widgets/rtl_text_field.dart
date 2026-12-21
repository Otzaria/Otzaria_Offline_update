import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../theme/theme_exports.dart';
import 'rtl_hard_break_workaround.dart';

final RegExp _rtlLetter = RegExp(
  '[\u0591-\u06EF\u06FA-\u08FF\u200F\u202B\u202E\uFB1D-\uFDFF\uFE70-\uFEFC]',
);

/// שדה הטקסט היחיד שמותר להשתמש בו לקלט.
/// ניווט החיצים, הבחירה והלחיצה ב-RTL תואמים ל-`RtlTextField` של אוצריא.
class RtlTextField extends StatefulWidget {
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final InputDecoration? decoration;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool enabled;

  /// מסתיר את התווים — שדה סיסמה. ראו `SaferModePasswordDialog`.
  final bool obscureText;

  /// כיוון קבוע לתוכן שהוא LTR מעצם טבעו (כתובת דואר), כמו הכלל ב-`Text`.
  final TextDirection? textDirection;
  final TextInputType? keyboardType;
  final bool autofocus;

  /// שורה אחת כברירת מחדל, כמו במקור. יותר מזה נדרש למי שמקליד פסקה — תשובה
  /// בהדרכה — ושם שדה בגובה שורה אינו קריא.
  final int minLines;
  final int maxLines;
  final int? maxLength;

  const RtlTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.decoration,
    this.onChanged,
    this.onSubmitted,
    this.enabled = true,
    this.obscureText = false,
    this.textDirection,
    this.keyboardType,
    this.autofocus = false,
    this.minLines = 1,
    this.maxLines = 1,
    this.maxLength,
  });

  @override
  State<RtlTextField> createState() => _RtlTextFieldState();
}

class _RtlTextFieldState extends State<RtlTextField> {
  late TextEditingController _effectiveController;
  late FocusNode _effectiveFocusNode;

  // בשדה רב-שורתי ה-TextField מקבל עותק עם \r\n, וה-controller של הקורא
  // נשאר עם \n בלבד.
  _HardBreakController? _rawController;
  final _expandMapper = HardBreakValueMapper(expand: true);
  final _collapseMapper = HardBreakValueMapper(expand: false);
  int _rawSyncDepth = 0;
  late String _lastChangedText;

  bool get _hardBreakWorkaroundActive => _rawController != null;

  TextEditingController get _boundController =>
      _rawController ?? _effectiveController;

  int? _tapPointer;
  Offset? _tapDownPosition;

  EditableTextState? get _editable =>
      _effectiveFocusNode.context?.findAncestorStateOfType<EditableTextState>();

  @override
  void initState() {
    super.initState();
    _effectiveController = widget.controller ?? TextEditingController();
    _effectiveFocusNode = widget.focusNode ?? FocusNode();
    _setUpHardBreakWorkaround();
  }

  @override
  void didUpdateWidget(RtlTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = widget.controller != oldWidget.controller;
    final multilineChanged =
        (widget.maxLines != 1) != (oldWidget.maxLines != 1);
    if (controllerChanged || multilineChanged) {
      _tearDownHardBreakWorkaround();
      if (controllerChanged) {
        if (oldWidget.controller == null) _effectiveController.dispose();
        _effectiveController = widget.controller ?? TextEditingController();
      }
      _setUpHardBreakWorkaround();
    }
    if (widget.focusNode != oldWidget.focusNode) {
      if (oldWidget.focusNode == null) _effectiveFocusNode.dispose();
      _effectiveFocusNode = widget.focusNode ?? FocusNode();
    }
  }

  @override
  void dispose() {
    _tearDownHardBreakWorkaround();
    if (widget.controller == null) _effectiveController.dispose();
    if (widget.focusNode == null) _effectiveFocusNode.dispose();
    super.dispose();
  }

  void _setUpHardBreakWorkaround() {
    _lastChangedText = _effectiveController.text;
    if (widget.maxLines == 1) return;
    // לא משנים כאן את ה-controller של הקורא: זה רץ בזמן build.
    _rawController = _HardBreakController(
      _effectiveController,
      _expandMapper.map(_effectiveController.value),
      _collapseMapper,
    );
    _rawController!.addListener(_syncCleanFromRawLive);
    _effectiveController.addListener(_syncRawFromCleanExternally);
  }

  void _tearDownHardBreakWorkaround() {
    if (!_hardBreakWorkaroundActive) return;
    _rawController!.removeListener(_syncCleanFromRawLive);
    _effectiveController.removeListener(_syncRawFromCleanExternally);
    _rawController!.dispose();
    _rawController = null;
  }

  /// מסנכרן גם תזוזת סמן בלבד: יש קוראים שקוראים את controller.selection
  /// ישירות, ו-onChanged מופעל רק כשהטקסט השתנה.
  void _syncCleanFromRawLive() {
    final mapped = _collapseMapper.map(
      _rawController!.stored,
      matchingText: _effectiveController.text,
    );
    final restored = _rawController!.restoredClean;
    final clean = restored != null && restored.text == mapped.text
        ? restored.copyWith(
            selection: mapped.selection,
            composing: mapped.composing,
          )
        : mapped;
    _rawSyncDepth++;
    try {
      if (_effectiveController.value != clean) {
        _effectiveController.value = clean;
      }
    } finally {
      _rawSyncDepth--;
    }
  }

  void _handleRawOnChanged(String rawText) {
    final text = _effectiveController.text;
    if (text == _lastChangedText) return;
    _lastChangedText = text;
    widget.onChanged?.call(text);
  }

  void _handleRawOnSubmitted(String rawText) {
    widget.onSubmitted?.call(_effectiveController.text);
  }

  void _syncRawFromCleanExternally() {
    if (_effectiveController.value ==
        _collapseMapper.map(
          _rawController!.value,
          matchingText: _effectiveController.text,
        )) {
      return;
    }
    final clean = _effectiveController.value;
    if (_rawSyncDepth == 0) _lastChangedText = clean.text;
    final raw = clean.composing.isValid && !clean.composing.isCollapsed
        ? clean
        : _expandMapper.map(clean, matchingText: _rawController!.text);
    if (_rawController!.value != raw) _rawController!.value = raw;
  }

  /// העתקה וגזירה של הטקסט הנקי, בלי ה-\r שהעוקף מוסיף.
  void _copySelection(CopySelectionTextIntent intent) {
    final value = _effectiveController.value;
    final selection = value.selection;
    if (!widget.enabled ||
        widget.obscureText ||
        !selection.isValid ||
        selection.isCollapsed) {
      return;
    }
    unawaited(
      Clipboard.setData(ClipboardData(text: selection.textInside(value.text)))
          .catchError((Object error, StackTrace stackTrace) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            context: ErrorDescription('while copying text'),
          ),
        );
      }),
    );
    final editable = _editable;
    if (editable == null) return;
    final raw = _boundController.value;
    if (intent.collapseSelection) {
      editable.userUpdateTextEditingValue(
        raw.replaced(raw.selection, ''),
        intent.cause,
      );
    }
    if (intent.cause == SelectionChangedCause.toolbar) {
      editable.hideToolbar(false);
    }
    editable.clipboardStatus.update();
  }

  /// "העתק" ו"גזור" בתפריט קוראים ישר לטקסט הגולמי; כאן הם מעתיקים את הנקי.
  /// null ב-`TextField` מבטל את התפריט, ולכן שדה בלי עקיפה מקבל את ברירת המחדל.
  Widget _buildContextMenu(BuildContext context, EditableTextState state) {
    if (!_hardBreakWorkaroundActive) {
      return AdaptiveTextSelectionToolbar.editableText(
          editableTextState: state);
    }
    final items = [
      for (final item in state.contextMenuButtonItems)
        switch (item.type) {
          ContextMenuButtonType.copy => item.copyWith(onPressed: () {
              _copySelection(CopySelectionTextIntent.copy);
              state.hideToolbar();
            }),
          ContextMenuButtonType.cut => item.copyWith(
              onPressed: () => _copySelection(
                const CopySelectionTextIntent.cut(
                    SelectionChangedCause.toolbar),
              ),
            ),
          _ => item,
        },
    ];
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: items,
    );
  }

  @override
  Widget build(BuildContext context) {
    final direction = widget.textDirection ?? Directionality.of(context);
    final isRtl = direction == TextDirection.rtl;
    final workaround = _hardBreakWorkaroundActive;

    Widget textField = TextField(
      controller: _boundController,
      focusNode: _effectiveFocusNode,
      // בלי decoration אין InputDecorator, וה-theme לא מצייר מסגרת — השדה
      // נעלם על רקע הדיאלוג.
      decoration: widget.decoration ?? const InputDecoration(),
      // 14 כמו `.field input`; ברירת המחדל של M3 היא 16.
      style: AppTextStyles.field,
      onChanged: workaround ? _handleRawOnChanged : widget.onChanged,
      onSubmitted: workaround ? _handleRawOnSubmitted : widget.onSubmitted,
      onTap: isRtl ? _snapTapPastLineEdge : null,
      enabled: widget.enabled,
      obscureText: widget.obscureText,
      autofocus: widget.autofocus,
      textDirection: direction,
      keyboardType: widget.keyboardType,
      textAlign: TextAlign.start,
      minLines: widget.minLines,
      maxLines: widget.maxLines,
      // \r\n הוא גרפמה אחת, ולכן המגבלה והמונה זהים לטקסט הנקי.
      maxLength: widget.maxLength,
      inputFormatters: workaround ? const [HardBreakInputFormatter()] : null,
      contextMenuBuilder: _buildContextMenu,
      // ברירת המחדל max מציירת בטקסט RTL רב-שורתי כל בחירה עד הקצה השמאלי.
      selectionWidthStyle: ui.BoxWidthStyle.tight,
    );

    // Win+V מדביק כשמקש Windows עדיין לחוץ; Ctrl+V הרגיל דורש meta כבוי.
    textField = Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.keyV, control: true, meta: true):
            PasteTextIntent(SelectionChangedCause.keyboard),
      },
      child: textField,
    );

    if (isRtl) {
      // רמת מילה: Ctrl ב-Windows/Linux, Alt ב-macOS/iOS.
      final wordByAlt = defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS;
      textField = CallbackShortcuts(
        bindings: {
          for (final right in [false, true])
            for (final shift in [false, true])
              for (final word in [false, true])
                SingleActivator(
                  right
                      ? LogicalKeyboardKey.arrowRight
                      : LogicalKeyboardKey.arrowLeft,
                  shift: shift,
                  control: word && !wordByAlt,
                  alt: word && wordByAlt,
                ): () => _handleArrowKey(
                      isVisualRight: right,
                      extendSelection: shift,
                      byWord: word,
                    ),
        },
        child: textField,
      );
    }

    if (workaround) {
      textField = Actions(
        actions: {
          CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
            onInvoke: (intent) {
              _copySelection(intent);
              return null;
            },
          ),
        },
        child: textField,
      );
    }

    return Listener(
      onPointerDown: (event) {
        if (isRtl && _tapPointer == null && event.buttons == kPrimaryButton) {
          _tapPointer = event.pointer;
          _tapDownPosition =
              HardwareKeyboard.instance.isShiftPressed ? null : event.position;
        }
      },
      onPointerUp: (event) {
        if (event.pointer == _tapPointer) _tapPointer = null;
      },
      onPointerCancel: (event) {
        if (event.pointer == _tapPointer) {
          _tapPointer = null;
          _tapDownPosition = null;
        }
      },
      child: textField,
    );
  }

  /// מטפל בלחיצת חץ ב-RTL לפי הסדר החזותי של מיקומי הסמן: החץ חוצה את
  /// הגרפמה שלידו בצד החץ, גם בגבול בין קטע עברי ללטיני.
  void _handleArrowKey({
    required bool isVisualRight,
    required bool extendSelection,
    bool byWord = false,
  }) {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    final editable = _editable;
    final selection = _boundController.selection;
    if (focusContext == null || editable == null || !selection.isValid) return;
    final render = editable.renderEditable;

    final TextPosition target;
    if (!extendSelection && !byWord && !selection.isCollapsed) {
      // כמו ב-Flutter: חץ בלי Shift מכווץ את הבחירה, כאן לקצה שבכיוון החץ.
      final start = TextPosition(offset: selection.start);
      final end = TextPosition(
        offset: selection.end,
        affinity: TextAffinity.upstream,
      );
      final s = _caretPoint(render, start);
      final e = _caretPoint(render, end);
      final toEnd = (e.dy - s.dy).abs() > 0.5
          ? !isVisualRight
          : (e.dx < s.dx) != isVisualRight;
      target = toEnd ? end : start;
    } else {
      // ה-affinity השמור, לא זה של extent: בבחירה פתוחה extent נצמד תמיד
      // לטקסט הנבחר, ובגבול בין קטעים זה מיקום חזותי אחר.
      final caret = TextPosition(
        offset: selection.extentOffset,
        affinity: selection.affinity,
      );
      var position = caret;
      final boundary = byWord ? render.wordBoundaries.moveByWordBoundary : null;
      while (true) {
        final step = _crossAdjacentText(
          render,
          position,
          isVisualRight,
          boundary: boundary,
        );
        if (step != null) {
          if (step.useNativeWord) {
            // במילה LTR שנגלשת נשמרת פעולת המילה המקורית.
            final index = (selection.affinity == TextAffinity.downstream
                    ? selection.extentOffset
                    : selection.extentOffset - 1)
                .clamp(0, _boundController.text.length - 1);
            final direction = render
                .getBoxesForSelection(
                  TextSelection(baseOffset: index, extentOffset: index + 1),
                )
                .firstOrNull
                ?.direction;
            Actions.invoke(
              focusContext,
              ExtendSelectionToNextWordBoundaryIntent(
                forward: direction == TextDirection.ltr
                    ? isVisualRight
                    : !isVisualRight,
                collapseSelection: !extendSelection,
              ),
            );
            return;
          }
          position = step.position;
        } else {
          final edge = _adjacentLineEdge(render, position, isVisualRight);
          if (edge == null) break;
          final crossedHardBreak = TextSelection(
            baseOffset: position.offset,
            extentOffset: edge.offset,
          ).textInside(_boundController.text).contains('\n');
          position = edge;
          if (byWord && !crossedHardBreak) continue;
        }
        // בבחירה פתוחה Flutter מתעלם משינוי affinity בלבד, גם בגלישת שורה.
        if (!extendSelection || position.offset != caret.offset) break;
      }
      target = position;
    }
    // כמו בתנועה הלוגית: downstream, אלא אם הוא מצויר במקום אחר (גבול קטעים).
    final downstream = TextPosition(offset: target.offset);
    final position =
        (_caretPoint(render, downstream) - _caretPoint(render, target))
                    .distance <
                0.5
            ? downstream
            : target;

    Actions.invoke(
      focusContext,
      UpdateSelectionIntent(
        editable.textEditingValue,
        extendSelection
            ? TextSelection(
                baseOffset: selection.baseOffset,
                extentOffset: position.offset,
                affinity: position.affinity,
              )
            : TextSelection.fromPosition(position),
        SelectionChangedCause.keyboard,
      ),
    );
  }

  /// חוצה גרפמה סמוכה, או מתקדם עד [boundary] כשהטווח בעל כיוון אחיד.
  /// null בקצה השורה.
  ({TextPosition position, bool useNativeWord})? _crossAdjacentText(
    RenderEditable render,
    TextPosition caret,
    bool toRight, {
    TextBoundary? boundary,
  }) {
    final text = _boundController.text;
    final from = _caretPoint(render, caret);
    // נקודה בתוך הגרפמה הסמוכה; המיקום שחוזר צמוד לאחד מקצותיה.
    final hit = render.getPositionForPoint(
      render.localToGlobal(
        Offset(
          toRight ? from.dx + render.cursorWidth + 1.5 : from.dx - 1.5,
          from.dy,
        ),
      ),
    );
    final chars = CharacterBoundary(text);
    final after =
        hit.affinity == TextAffinity.downstream && hit.offset < text.length;
    if (!after && hit.offset == 0) return null;
    final grapheme = chars.getTextBoundaryAt(
      after ? hit.offset : hit.offset - 1,
    );
    final box = render
        .getBoxesForSelection(
          TextSelection(baseOffset: grapheme.start, extentOffset: grapheme.end),
        )
        .firstOrNull;
    if (box == null) return null;
    // הקצה השמאלי של גרפמה LTR הוא תחילתה, ושל RTL — סופה.
    final position = (box.direction == TextDirection.ltr) != toRight
        ? TextPosition(offset: grapheme.start)
        : TextPosition(offset: grapheme.end, affinity: TextAffinity.upstream);
    final moved = _caretPoint(render, position) - from;
    if (moved.dy.abs() > 0.5) return null;
    if (toRight ? moved.dx <= 0.5 : moved.dx >= -0.5) return null;
    if (boundary == null) return (position: position, useNativeWord: false);

    final forward = position.offset == grapheme.end;
    final leading = boundary.getLeadingTextBoundaryAt(grapheme.end - 1) ?? 0;
    final trailing =
        boundary.getTrailingTextBoundaryAt(grapheme.start) ?? text.length;
    // במילה LTR נגלשת, הגבול הלוגי עשוי להיות בשורה הפוכה לכיוון החץ.
    if (box.direction == TextDirection.ltr &&
        render.getLineAtOffset(TextPosition(offset: leading)).start !=
            render
                .getLineAtOffset(
                  TextPosition(
                    offset: trailing,
                    affinity: TextAffinity.upstream,
                  ),
                )
                .start) {
      return (position: position, useNativeWord: true);
    }
    final limit = forward ? trailing : leading;
    final mixedWord = render
        .getBoxesForSelection(
          TextSelection(
            baseOffset: forward ? grapheme.start : limit,
            extentOffset: forward ? limit : grapheme.end,
          ),
        )
        .any((part) => part.direction != box.direction);
    // פעולת המילה המובנית לוגית ולכן במילה מעורבת (מספר ליד אות, "5%") היא
    // מקפיצה את הסמן לצד ההפוך; צועדים גרפמה אחת.
    if (mixedWord) return (position: position, useNativeWord: false);

    final offset = forward
        ? chars.getLeadingTextBoundaryAt(limit)!
        : chars.getTrailingTextBoundaryAt(limit - 1)!;
    return (
      position: TextPosition(
        offset: offset,
        affinity: forward ? TextAffinity.upstream : TextAffinity.downstream,
      ),
      useNativeWord: false,
    );
  }

  /// בקצה השורה החץ עובר לשורה הסמוכה בסדר הקריאה (שמאלה = הבאה), אל הקצה
  /// שממנו ממשיכים לקרוא. null כשאין שורה כזו.
  TextPosition? _adjacentLineEdge(
    RenderEditable render,
    TextPosition caret,
    bool toRight,
  ) {
    final text = _boundController.text;
    final chars = CharacterBoundary(text);
    final from = _caretPoint(render, caret);
    final lineHeight = render.preferredLineHeight;
    final hit = render.getPositionForPoint(
      render.localToGlobal(
        from.translate(0, toRight ? -lineHeight : lineHeight),
      ),
    );
    // בעוקף שבירת השורה המיקום עשוי ליפול בין \r ל-\n — חוזרים לתחילת הגרפמה.
    final edge = TextPosition(
      offset: chars.getLeadingTextBoundaryAt(hit.offset)!,
      affinity: hit.affinity,
    );
    if ((_caretPoint(render, edge).dy - from.dy).abs() < 0.5) return null;
    // בשורה האחרונה הריקה getLineAtOffset מחזיר את השורה שלפניה.
    if (edge.offset == text.length && text.endsWith('\n')) {
      return edge;
    }
    // בוחרים תיבה קיצונית בשאילתה אחת; נקודה מחוץ לטקסט אינה אמינה.
    final line = render.getLineAtOffset(edge);
    // מדלגים על גרפמת השבירה לפני בחירת התיבה החזותית.
    final lineEnd = chars.getLeadingTextBoundaryAt(line.end)!;
    final contentEnd =
        lineEnd > line.start && text.codeUnitAt(lineEnd - 1) == 10
            ? chars.getLeadingTextBoundaryAt(lineEnd - 1)!
            : lineEnd;
    ui.TextBox? outer;
    for (final box in render.getBoxesForSelection(
      TextSelection(baseOffset: line.start, extentOffset: contentEnd),
    )) {
      if (box.left == box.right) continue;
      if (outer == null ||
          (toRight ? box.left < outer.left : box.right > outer.right)) {
        outer = box;
      }
    }
    if (outer == null) return edge;
    final inset = ((outer.right - outer.left) / 2).clamp(0.0, 0.1);
    final edgeHit = render.getPositionForPoint(
      render.localToGlobal(
        Offset(
          toRight ? outer.left + inset : outer.right - inset,
          (outer.top + outer.bottom) / 2,
        ),
      ),
    );
    final after = edgeHit.affinity == TextAffinity.downstream &&
        edgeHit.offset < text.length;
    if (!after && edgeHit.offset == 0) return edge;
    final grapheme = chars.getTextBoundaryAt(
      after ? edgeHit.offset : edgeHit.offset - 1,
    );
    final forward = (outer.direction == TextDirection.ltr) != toRight;
    return TextPosition(
      offset: forward ? grapheme.end : grapheme.start,
      affinity: forward ? TextAffinity.upstream : TextAffinity.downstream,
    );
  }

  /// לחיצה מעבר לקצה של שורת RTL: המנוע מחזיר את קצה מילת ה-LTR שבקצה, ולכן
  /// הסמן עובר לקצה הלוגי של השורה (משמאל — סופה, מימין — תחילתה).
  void _snapTapPastLineEdge() {
    final point = _tapDownPosition;
    _tapDownPosition = null;
    if (!mounted || point == null) return;
    final editable = _editable;
    final controller = _boundController;
    final selection = controller.selection;
    final text = controller.text;
    if (editable == null ||
        !selection.isValid ||
        !selection.isCollapsed ||
        selection.end > text.length) {
      return;
    }
    final render = editable.renderEditable;
    var position = selection.extent;
    // אחרי LF, פגיעת upstream בשולי השורה שייכת לשורה שלפני השבר.
    if (position.affinity == TextAffinity.upstream &&
        position.offset > 0 &&
        text.codeUnitAt(position.offset - 1) == 10) {
      position = TextPosition(
        offset: snapOffsetOutOfCrlf(text, position.offset - 1),
      );
    }
    final line = render.getLineAtOffset(position);
    // לפני פריסה של ערך חדש השורה לא ידועה.
    if (!line.isValid || line.end > text.length) return;
    var end = line.end;
    while (end > line.start &&
        (text.codeUnitAt(end - 1) == 10 || text.codeUnitAt(end - 1) == 13)) {
      end--;
    }
    final boxes = render.getBoxesForSelection(
      TextSelection(baseOffset: line.start, extentOffset: end),
    );
    final tap = render.globalToLocal(point);
    // רק כשהלחיצה בגובה השורה של הסמן: אחרי שבירת שורה המנוע עשוי להחזיר
    // מיקום בשורה הבאה.
    if (!boxes.any((box) => box.direction == TextDirection.rtl) ||
        !boxes.any((box) => tap.dy >= box.top && tap.dy <= box.bottom)) {
      return;
    }
    final x = tap.dx;
    final TextSelection target;
    if (boxes.every((box) => x < box.left)) {
      // בגלישה רכה upstream משאיר את הסמן בסוף השורה ולא בתחילת הבאה.
      final wraps = end < text.length &&
          !TextLayoutMetrics.isLineTerminator(text.codeUnitAt(end));
      target = TextSelection.collapsed(
        offset: end,
        affinity: wraps ? TextAffinity.upstream : TextAffinity.downstream,
      );
    } else if (boxes.every((box) => x > box.right)) {
      target = TextSelection.collapsed(offset: line.start);
    } else {
      return;
    }
    // גם תיבות של פיסוק לטיני עשויות לקבל כיוון RTL.
    if (target != selection &&
        _rtlLetter.hasMatch(text.substring(line.start, end))) {
      controller.selection = target;
    }
  }

  /// מרכז הסמן ב-[position] בקואורדינטות של [render], כולל הגלילה.
  Offset _caretPoint(RenderEditable render, TextPosition position) => render
      .getEndpointsForSelection(TextSelection.fromPosition(position))
      .first
      .point
      .translate(0, -render.preferredLineHeight / 2);
}

/// מציג את העיצוב של ה-controller של הקורא כשהעוקף לא הוסיף לטקסט CR.
class _HardBreakController extends TextEditingController {
  final TextEditingController source;
  final HardBreakValueMapper _collapseMapper;

  _HardBreakController(
    this.source,
    TextEditingValue initial,
    this._collapseMapper,
  ) : super.fromValue(initial);

  @override
  TextEditingValue get value {
    final raw = super.value;
    final clean = source.value;
    // גם מטא-נתונים של בקר הקורא צריכים להגיע להיסטוריית הביטול של השדה.
    return raw == clean ? clean : HardBreakValue(raw, clean);
  }

  /// הערך כפי שהוצב, בלי העטיפה של הערך הנקי.
  TextEditingValue get stored => super.value;

  /// הערך הנקי שנושא הערך שמוצב כרגע, רק בזמן ההצבה (ביטול/ביצוע חוזר).
  TextEditingValue? restoredClean;

  @override
  set value(TextEditingValue value) {
    restoredClean = value is HardBreakValue ? value.clean : null;
    var raw = value is HardBreakValue ? value.plain : value;
    // לחיצה בסוף שורה נוחתת בין \r ל-\n, ושם הסמן מצויר ומקליד בשורה הבאה.
    final selection = raw.selection;
    final base = snapOffsetOutOfCrlf(raw.text, selection.baseOffset);
    final extent = snapOffsetOutOfCrlf(raw.text, selection.extentOffset);
    if (base != selection.baseOffset || extent != selection.extentOffset) {
      raw = raw.copyWith(
        selection: selection.copyWith(baseOffset: base, extentOffset: extent),
      );
    }
    try {
      super.value = raw;
    } finally {
      restoredClean = null;
    }
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (source.text == text) {
      return source.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final composing = withComposing && stored.isComposingRangeValid;
    final sameComposing = !composing ||
        _collapseMapper.map(stored, matchingText: source.text).composing ==
            source.value.composing;
    final span = sameComposing
        ? source.buildTextSpan(
            context: context,
            style: style,
            withComposing: composing,
          )
        : null;
    final expanded = span?.children == null ? null : _expandSpan(span!);
    if (expanded != null &&
        expanded.toPlainText(includeSemanticsLabels: false) == text) {
      return expanded;
    }
    return super.buildTextSpan(
      context: context,
      style: style,
      withComposing: withComposing,
    );
  }

  static final RegExp _newline = RegExp(r'\r\n|\n');

  /// null כשיש בעץ משהו שאינו טקסט, ואז אי אפשר להבטיח שההרחבה מדויקת.
  static TextSpan? _expandSpan(TextSpan span) {
    final children = <InlineSpan>[];
    for (final child in span.children ?? const <InlineSpan>[]) {
      if (child is! TextSpan) return null;
      final expanded = _expandSpan(child);
      if (expanded == null) return null;
      children.add(expanded);
    }
    return TextSpan(
      text: span.text?.replaceAll(_newline, '\r\n'),
      children: children.isEmpty ? null : children,
      style: span.style,
    );
  }
}
