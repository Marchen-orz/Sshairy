import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:re_editor/re_editor.dart';

import '../../../design/menu.dart';
import '../../../design/theme.dart';

/// A long document edited by line, so a keystroke costs one line's layout instead of the whole text's.
class LargeTextController extends ChangeNotifier {
  LargeTextController(String text) : _code = CodeLineEditingController.fromText(text) {
    _seen = _code.codeLines;
    _code.addListener(_changed);
  }

  /// Longer text than this is slow in a text field, which lays all of it out again on every key.
  static const minLength = 96 * 1024;

  /// Whether [text] is worth it and survives being split into lines: mixed line endings would not. Touch platforms
  /// keep the system text field for its selection handles and keyboards.
  static bool handles(String text) =>
      text.length > minLength &&
      !text.contains('\r') &&
      const {TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.linux}.contains(defaultTargetPlatform);

  final CodeLineEditingController _code;
  late CodeLines _seen;
  late CodeLineSelection _selection = _code.selection;
  String? _text;
  List<int>? _starts;

  /// Called after the text itself changed, not only the selection.
  VoidCallback? onEdited;

  void _changed() {
    final edited = !identical(_seen, _code.codeLines);
    // The editor also notifies while it is being built, with nothing changed.
    if (!edited && _selection == _code.selection) return;
    _selection = _code.selection;
    if (edited) {
      _seen = _code.codeLines;
      _text = null;
      _starts = null;
    }
    notifyListeners();
    if (edited) onEdited?.call();
  }

  String get text => _text ??= _code.text;

  /// Identifies the current text for [changedSince], without joining the lines.
  Object get mark => _code.codeLines;
  bool changedSince(Object mark) => _code.codeLines != mark;

  /// The caret's 1-based line and column.
  (int, int) get position => (_code.selection.extentIndex + 1, _code.selection.extentOffset + 1);

  /// Where the caret is in [text].
  int get caret => _lineStarts[_code.selection.extentIndex] + _code.selection.extentOffset;

  String get selectedText => _code.selection.isCollapsed ? '' : _code.selectedText;

  List<int> get _lineStarts {
    if (_starts case final starts?) return starts;
    final lines = _code.codeLines;
    var at = 0;
    return _starts = [for (var i = 0; i < lines.length; i++) (at, at += lines[i].length + 1).$1];
  }

  CodeLinePosition _position(int offset) {
    final starts = _lineStarts;
    var lo = 0, hi = starts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      starts[mid] <= offset ? lo = mid : hi = mid - 1;
    }
    return CodeLinePosition(index: lo, offset: offset - starts[lo]);
  }

  /// Selects [start] to [end] and brings it into view.
  void select(int start, int end) {
    final from = _position(start), to = _position(end);
    _code.selection = CodeLineSelection(
      baseIndex: from.index,
      baseOffset: from.offset,
      extentIndex: to.index,
      extentOffset: to.offset,
    );
    _code.makePositionCenterIfInvisible(to);
  }

  /// Replaces the selection.
  void insert(String text) => _code.replaceSelection(text);

  /// Replaces [start] to [end] and puts the caret after it, as one undo step.
  void replace(int start, int end, String text) {
    final from = _position(start), to = _position(end);
    _code.replaceSelection(
      text,
      CodeLineSelection(baseIndex: from.index, baseOffset: from.offset, extentIndex: to.index, extentOffset: to.offset),
    );
  }

  /// Replaces everything, as one undo step.
  void replaceAll(String text, int caret) {
    replace(0, this.text.length, text);
    final at = _position(caret);
    _code.selection = CodeLineSelection.collapsed(index: at.index, offset: at.offset);
    _code.makePositionCenterIfInvisible(at);
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }
}

/// The editing surface of a [LargeTextController], with line numbers.
class LargeTextEditor extends StatefulWidget {
  const LargeTextEditor({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.scroll,
    required this.style,
    required this.readOnly,
    this.autofocus = true,
  });

  final LargeTextController controller;
  final FocusNode focusNode;
  final ScrollController scroll;
  final TextStyle style;
  final bool readOnly, autofocus;

  @override
  State<LargeTextEditor> createState() => _LargeTextEditorState();
}

class _LargeTextEditorState extends State<LargeTextEditor> {
  late final _scroll = CodeScrollController(verticalScroller: widget.scroll);

  @override
  void dispose() {
    _scroll.horizontalScroller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = MediaQuery.textScalerOf(context).scale(widget.style.fontSize ?? 14);
    final numbers = widget.style.copyWith(fontSize: size, color: scheme.onSurfaceVariant);
    return CodeEditor(
      controller: widget.controller._code,
      focusNode: widget.focusNode,
      scrollController: _scroll,
      toolbarController: _ContextMenu(readOnly: widget.readOnly),
      shortcutsActivatorsBuilder: const _Shortcuts(),
      chunkAnalyzer: const NonCodeChunkAnalyzer(),
      autofocus: widget.autofocus,
      autocompleteSymbols: false,
      wordWrap: true,
      readOnly: widget.readOnly,
      padding: const EdgeInsets.fromLTRB(Space.sm, Space.xs, Space.sm, Space.xs),
      style: CodeEditorStyle(
        fontSize: size,
        fontFamily: widget.style.fontFamily,
        fontFamilyFallback: widget.style.fontFamilyFallback,
        fontHeight: widget.style.height,
        textColor: widget.style.color ?? scheme.onSurface,
        cursorColor: scheme.primary,
        selectionColor: scheme.primary.withValues(alpha: .3),
      ),
      indicatorBuilder: (context, controller, _, notifier) => ColoredBox(
        color: scheme.surfaceContainerLow,
        child: Padding(
          padding: const EdgeInsets.only(left: Space.sm, right: Space.md),
          child: DefaultCodeLineNumber(
            controller: controller,
            notifier: notifier,
            textStyle: numbers,
            focusedTextStyle: numbers.copyWith(color: scheme.onSurface),
          ),
        ),
      ),
    );
  }
}

/// Only the keys a text field has too; finding, saving and Tab belong to the window around it.
class _Shortcuts extends DefaultCodeShortcutsActivatorsBuilder {
  const _Shortcuts();

  @override
  List<ShortcutActivator>? build(CodeShortcutType type) => switch (type) {
    CodeShortcutType.lineSelect ||
    CodeShortcutType.lineDelete ||
    CodeShortcutType.lineMoveUp ||
    CodeShortcutType.lineMoveDown ||
    CodeShortcutType.indent ||
    CodeShortcutType.outdent ||
    CodeShortcutType.transposeCharacters ||
    CodeShortcutType.singleLineComment ||
    CodeShortcutType.multiLineComment ||
    CodeShortcutType.find ||
    CodeShortcutType.findToggleMatchCase ||
    CodeShortcutType.findToggleRegex ||
    CodeShortcutType.replace ||
    CodeShortcutType.save ||
    CodeShortcutType.esc => const [],
    _ => super.build(type),
  };
}

class _ContextMenu implements SelectionToolbarController {
  const _ContextMenu({required this.readOnly});

  final bool readOnly;

  @override
  Future<void> show({
    required BuildContext context,
    required CodeLineEditingController controller,
    required TextSelectionToolbarAnchors anchors,
    Rect? renderRect,
    required LayerLink layerLink,
    required ValueNotifier<bool> visibility,
  }) async {
    final l = MaterialLocalizations.of(context);
    final selected = !controller.selection.isCollapsed;
    final run = await showAppMenu<VoidCallback>(
      context: context,
      anchor: anchors.primaryAnchor & Size.zero,
      items: [
        if (!readOnly) AppMenuItem(value: controller.cut, label: l.cutButtonLabel, enabled: selected),
        AppMenuItem(value: controller.copy, label: l.copyButtonLabel, enabled: selected),
        if (!readOnly) AppMenuItem(value: controller.paste, label: l.pasteButtonLabel),
        AppMenuItem(value: controller.selectAll, label: l.selectAllButtonLabel),
      ],
    );
    run?.call();
  }

  @override
  void hide(BuildContext context) {}
}
