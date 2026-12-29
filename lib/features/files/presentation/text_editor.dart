import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../design/dialog.dart';
import '../../../design/floating_window.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../adapters/large_text_editor.dart';
import '../adapters/markdown_preview.dart';
import '../application/text_editor.dart' show maxTextEditorBytes;
import '../domain/json_format.dart';
import '../domain/open_with.dart' show fileTypeKey, isMarkdownFile;
import 'editor_highlight.dart';
import 'file_text.dart';

/// Opens [text] in a floating editor window (docs/UI.md §6) and completes when that window closes. With [id], a
/// second call for the same file raises the open window instead. Markdown opens rendered unless [source] is set.
/// A [preview] leaves the text unfocused, so Space closes it, until the text is clicked.
Future<void> showTextEditor(
  BuildContext context, {
  Object? id,
  required String name,
  required String text,
  required Future<String?> Function(String) save,
  bool remote = false,
  bool pending = false,
  bool source = false,
  bool preview = false,
}) => showFloatingWindow(
  context,
  id: ('textEditor', id ?? Object()),
  label: name,
  builder: (context, window) => _TextEditor(
    window: window,
    name: name,
    text: text,
    save: save,
    remote: remote,
    pending: pending,
    source: source,
    preview: preview,
  ),
);

/// Restores and raises the editor already open for [id]; false when there is none.
bool revealTextEditor(Object id) => revealFloatingWindow(('textEditor', id));

class _TextEditor extends StatefulWidget {
  const _TextEditor({
    required this.window,
    required this.name,
    required this.text,
    required this.save,
    required this.remote,
    required this.pending,
    required this.source,
    required this.preview,
  });

  final FloatingWindow window;
  final String name, text;
  final Future<String?> Function(String) save;
  final bool remote, pending, source, preview;

  @override
  State<_TextEditor> createState() => _TextEditorState();
}

enum _ToolError { invalidJson, tooLarge }

class _TextEditorState extends State<_TextEditor> {
  /// Holds the document instead of [_text] when it is long.
  late final _large = LargeTextController.handles(widget.text) ? LargeTextController(widget.text) : null;
  late final _text = EditorTextController(widget.name, text: _large == null ? widget.text : '');
  late final Listenable _document = _large ?? _text;
  late final _canFormat = fileTypeKey(widget.name) == 'ext:json';
  late final _isMarkdown = isMarkdownFile(widget.name);
  late var _previewMarkdown =
      _isMarkdown && !widget.source && widget.text.trim().isNotEmpty && MarkdownPreview.fits(widget.text);

  /// Opened as a preview and not typed into yet: Space still closes the window.
  late var _reading = widget.preview;
  final _query = TextEditingController(), _replacement = TextEditingController();
  final _editorFocus = FocusNode(), _queryFocus = FocusNode();
  final _scroll = ScrollController();
  List<int> _matches = const [];
  int _active = -1;
  var _showFind = false, _showReplace = false;
  _ToolError? _toolError;
  late Object _savedMark = _mark;
  late bool _pending = widget.pending;
  var _saving = false, _confirming = false, _saved = false;
  String? _error;
  String? _linesOf;
  List<int> _starts = const [0];

  String get _value => _large?.text ?? _text.text;
  Object get _mark => _large?.mark ?? _text.text;
  bool get _dirty => _large?.changedSince(_savedMark) ?? _text.text != _savedMark;
  bool get _canSave => !_saving && (_dirty || _error != null || _pending);

  /// Where each line begins.
  List<int> get _lineStarts {
    final text = _text.text;
    if (!identical(text, _linesOf)) {
      _linesOf = text;
      final starts = [0];
      for (var i = 0; i < text.length; i++) {
        if (text.codeUnitAt(i) == 10) starts.add(i + 1);
      }
      _starts = starts;
    }
    return _starts;
  }

  /// The 1-based line holding [offset].
  int _lineOf(int offset) {
    final starts = _lineStarts;
    var lo = 0, hi = starts.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (starts[mid] <= offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return math.max(1, lo);
  }

  @override
  void initState() {
    super.initState();
    _text.selection = const TextSelection.collapsed(offset: 0);
    _document.addListener(_label);
    _large?.onEdited = () {
      if (_showFind || _toolError != null) _textChanged(_value);
    };
    _editorFocus.addListener(() {
      if (_reading && _editorFocus.hasFocus) setState(() => _reading = false);
    });
    // Autofocus gives way to the file list the window was opened from.
    if (!_previewMarkdown && !_reading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_previewMarkdown && (ModalRoute.of(context)?.isCurrent ?? true)) _editorFocus.requestFocus();
      });
    }
    widget.window.confirmClose = () async => (!_dirty && !_saving) || await _confirmDiscard();
  }

  @override
  void dispose() {
    widget.window.confirmClose = null;
    _text.dispose();
    _large?.dispose();
    _query.dispose();
    _replacement.dispose();
    _editorFocus.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _label() => widget.window.label.value = _dirty ? '● ${widget.name}' : widget.name;

  void _openFind({bool replace = false}) {
    if (_previewMarkdown) return;
    final selection = _text.selection;
    final seed = _large?.selectedText ?? (selection.isValid ? selection.textInside(_text.text) : '');
    if (!_showFind && seed.isNotEmpty && seed.length <= 256 && !seed.contains('\n')) _query.text = seed;
    _showFind = true;
    _reading = false;
    _showReplace = replace;
    _refreshMatches(at: _active < 0 ? 0 : _matches[_active], reveal: true);
    _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
    _queryFocus.requestFocus();
  }

  void _escape() {
    if (!_showFind) return;
    setState(() {
      _showFind = false;
      if (_toolError == _ToolError.tooLarge) _toolError = null;
      _matches = const [];
      _active = -1;
    });
    _text.searchMatch = null;
    _editorFocus.requestFocus();
  }

  void _refreshMatches({int at = 0, bool reveal = false}) {
    final query = _query.text;
    final matches = _showFind && query.isNotEmpty
        ? query.allMatches(_value).map((match) => match.start).toList(growable: false)
        : const <int>[];
    final index = matches.indexWhere((start) => start >= at);
    setState(() {
      _matches = matches;
      _active = matches.isEmpty ? -1 : (index < 0 ? 0 : index);
    });
    _markMatch(reveal: reveal);
  }

  void _moveMatch(int step) {
    if (_matches.isEmpty) return;
    setState(() => _active = (_active + step) % _matches.length);
    _markMatch(reveal: true);
  }

  void _markMatch({required bool reveal}) {
    final start = _active < 0 ? null : _matches[_active];
    final selection = start == null ? null : TextSelection(baseOffset: start, extentOffset: start + _query.text.length);
    if (_large case final large?) {
      if (reveal && selection != null) large.select(selection.start, selection.end);
      return;
    }
    _text.searchMatch = selection;
    if (!reveal || selection == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final editor = _editorFocus.context;
      if (!mounted ||
          editor == null ||
          !_showFind ||
          _active < 0 ||
          _matches[_active] != selection.start ||
          _query.text.length != selection.end - selection.start) {
        return;
      }
      Actions.maybeInvoke(editor, UpdateSelectionIntent(_text.value, selection, SelectionChangedCause.keyboard));
    });
  }

  void _textChanged(String _) {
    _toolError = null;
    _refreshMatches(at: _large?.caret ?? _text.selection.start);
  }

  void _applyEdit(String value, int caret, {bool reveal = false}) {
    _toolError = null;
    final offset = caret.clamp(0, value.length);
    if (_large case final large?) {
      large.replaceAll(value, offset);
    } else {
      _text.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: offset),
      );
    }
    _refreshMatches(at: caret, reveal: reveal);
  }

  /// Tab indents the way the file already does: tabs, else its first run of leading spaces, else four spaces.
  void _indent() {
    if (_saving) return;
    final text = _value;
    final unit = RegExp(r'^\t', multiLine: true).hasMatch(text)
        ? '\t'
        : ' ' * (RegExp(r'^( +)\S', multiLine: true).firstMatch(text)?.group(1)!.length.clamp(2, 8) ?? 4);
    if (_large case final large?) return large.insert(unit);
    final value = _text.value;
    if (!value.selection.isValid) return;
    final next = value.replaced(value.selection, unit);
    if (next.text.length > maxTextEditorBytes) return;
    _text.value = next;
    _textChanged(next.text);
  }

  void _replace({required bool all}) {
    if (_saving || _active < 0) return;
    final before = _value;
    final query = _query.text, replacement = _replacement.text;
    if (query == replacement) {
      if (!all) _moveMatch(1);
      return;
    }
    final count = all ? _matches.length : 1;
    if (before.length + (replacement.length - query.length) * count > maxTextEditorBytes) {
      setState(() => _toolError = _ToolError.tooLarge);
      return;
    }
    final start = _matches[_active];
    if (all) {
      _applyEdit(before.replaceAll(query, replacement), 0);
      _editorFocus.requestFocus();
    } else if (_large case final large?) {
      large.replace(start, start + query.length, replacement);
      _refreshMatches(at: start + replacement.length, reveal: true);
    } else {
      _applyEdit(
        before.replaceRange(start, start + query.length, replacement),
        start + replacement.length,
        reveal: true,
      );
    }
  }

  void _format() {
    if (_saving) return;
    try {
      final formatted = formatEditorJson(_value, maxLength: maxTextEditorBytes);
      if (formatted == null) {
        setState(() => _toolError = _ToolError.tooLarge);
        return;
      }
      if (formatted != _value) _applyEdit(formatted, _large?.caret ?? _text.selection.start);
      _editorFocus.requestFocus();
    } on FormatException {
      setState(() => _toolError = _ToolError.invalidJson);
    }
  }

  void _togglePreview() {
    setState(() => _previewMarkdown = !_previewMarkdown);
    if (_previewMarkdown) return;
    // The editor takes focus only once it is rebuilt without its focus exclusion.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _previewMarkdown) return;
      final offset = _scroll.offset;
      _editorFocus.requestFocus();
      FocusManager.instance.applyFocusChangesIfNeeded();
      // Gaining focus scrolls to the caret in the next frame; stay where the user was reading.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(offset);
      });
    });
  }

  Widget _tool(String label, IconData icon, VoidCallback? action, {Key? key}) => IconButton(
    key: key,
    tooltip: label,
    visualDensity: VisualDensity.compact,
    onPressed: action,
    icon: Icon(icon, size: Space.lg),
  );

  Widget _findBar(AppLocalizations l) => Padding(
    padding: const EdgeInsets.fromLTRB(Space.sm, Space.xs, Space.xs, Space.xs),
    child: Column(
      spacing: Space.xs,
      children: [
        Row(
          children: [
            Expanded(
              child: CallbackShortcuts(
                bindings: {const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => _moveMatch(-1)},
                child: TextField(
                  controller: _query,
                  focusNode: _queryFocus,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(hintText: l.find, isDense: true),
                  onChanged: (_) {
                    if (_toolError == _ToolError.tooLarge) _toolError = null;
                    _refreshMatches(reveal: true);
                  },
                  onEditingComplete: () {},
                  onSubmitted: (_) => _moveMatch(1),
                ),
              ),
            ),
            if (_query.text.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.xs),
                child: Semantics(
                  liveRegion: true,
                  child: Text(l.matchCount(_active + 1, _matches.length), softWrap: false),
                ),
              ),
            _tool(l.previous, AppIcons.keyboard_arrow_up, _active < 0 ? null : () => _moveMatch(-1)),
            _tool(l.next, AppIcons.keyboard_arrow_down, _active < 0 ? null : () => _moveMatch(1)),
            _tool(l.editCloseFind, AppIcons.close, _escape),
          ],
        ),
        if (_showReplace)
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _replacement,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(hintText: l.editReplaceWith, isDense: true),
                  onChanged: (_) {
                    if (_toolError == _ToolError.tooLarge) setState(() => _toolError = null);
                  },
                  onEditingComplete: () {},
                  onSubmitted: (_) => _replace(all: false),
                ),
              ),
              _tool(l.replace, AppIcons.find_replace, _saving || _active < 0 ? null : () => _replace(all: false)),
              _tool(l.editReplaceAll, AppIcons.done_all, _saving || _active < 0 ? null : () => _replace(all: true)),
            ],
          ),
      ],
    ),
  );

  Future<void> _save() async {
    if (!_canSave || _confirming) return;
    final value = _value, mark = _mark;
    setState(() => _saving = true);
    try {
      final error = await widget.save(value);
      if (!mounted) return;
      setState(() {
        _savedMark = mark;
        _pending = error != null;
        _saved = error == null;
        _error = error == null ? null : fileErrorCode(AppLocalizations.of(context), error);
      });
      _label();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _saved = false;
        _error = fileError(AppLocalizations.of(context), error);
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirmDiscard() async {
    if (_confirming || !mounted) return false;
    final l = AppLocalizations.of(context);
    _confirming = true;
    final discard = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(l.editDiscardInput),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.discard)),
        ],
      ),
    );
    _confirming = false;
    return discard == true;
  }

  Future<void> _close() async {
    if (_saving || _confirming) return;
    if (_dirty && !await _confirmDiscard()) return;
    if (mounted) widget.window.close();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final toolError = switch (_toolError) {
      _ToolError.invalidJson => l.editInvalidJson,
      _ToolError.tooLarge => l.editTextTooLarge,
      null => null,
    };
    final status = _saving
        ? (widget.remote ? l.esUploading : l.save)
        : toolError ?? _error ?? (_saved && !_dirty ? (widget.remote ? l.editSynced : l.mobileFileSaved) : null);
    final textStyle = mono(context, theme.textTheme.bodyMedium);
    final small = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    const divider = Divider(height: 1, thickness: 1);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openFind,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openFind,
        const SingleActivator(LogicalKeyboardKey.keyH, control: true): () => _openFind(replace: true),
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true, alt: true): () => _openFind(replace: true),
        const SingleActivator(LogicalKeyboardKey.escape): _escape,
      },
      child: SpaceToClose(
        window: widget.window,
        enabled: _previewMarkdown || _reading,
        onClose: _close,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FloatingWindowBar(
              onClose: _saving ? () {} : _close,
              title: ListenableBuilder(
                listenable: _document,
                builder: (context, _) => Row(
                  children: [
                    if (_dirty) ...[
                      Icon(AppIcons.circle, size: Space.sm, color: scheme.primary),
                      const SizedBox(width: Space.sm),
                    ],
                    Flexible(
                      child: Tooltip(
                        message: widget.name,
                        child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                if (_isMarkdown)
                  _tool(
                    _previewMarkdown ? l.editFile : l.previewFile,
                    _previewMarkdown ? AppIcons.edit_outlined : AppIcons.visibility_outlined,
                    _togglePreview,
                    key: const ValueKey('text-editor-md-toggle'),
                  ),
                if (!_previewMarkdown) ...[
                  _tool(l.find, AppIcons.search, _openFind),
                  _tool(l.editReplaceWith, AppIcons.find_replace, () => _openFind(replace: true)),
                  if (_canFormat) _tool(l.editFormatJson, AppIcons.format_align_left, _saving ? null : _format),
                ],
                ListenableBuilder(
                  listenable: _document,
                  builder: (context, _) => _tool(l.save, AppIcons.save_outlined, _canSave ? _save : null),
                ),
              ],
            ),
            divider,
            if (_showFind && !_previewMarkdown) ...[_findBar(l), divider],
            Expanded(
              child: IndexedStack(
                index: _previewMarkdown ? 1 : 0,
                children: [
                  ExcludeFocus(
                    excluding: _previewMarkdown,
                    child: _large != null
                        ? CallbackShortcuts(
                            bindings: {const SingleActivator(LogicalKeyboardKey.tab): _indent},
                            child: LargeTextEditor(
                              controller: _large,
                              focusNode: _editorFocus,
                              scroll: _scroll,
                              style: textStyle,
                              readOnly: _saving,
                              autofocus: !widget.preview,
                            ),
                          )
                        : LayoutBuilder(
                            builder: (context, _) => Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                ColoredBox(
                                  color: scheme.surfaceContainerLow,
                                  child: _LineGutter(
                                    text: _text,
                                    scroll: _scroll,
                                    style: textStyle.copyWith(color: scheme.onSurfaceVariant),
                                    current: textStyle.copyWith(color: scheme.onSurface),
                                    lineStarts: () => _lineStarts,
                                    lineOf: _lineOf,
                                    editor: () => _editorFocus.context?.findAncestorStateOfType<EditableTextState>(),
                                  ),
                                ),
                                Expanded(
                                  child: CallbackShortcuts(
                                    bindings: {const SingleActivator(LogicalKeyboardKey.tab): _indent},
                                    child: TextField(
                                      controller: _text,
                                      focusNode: _editorFocus,
                                      scrollController: _scroll,
                                      autofocus: !widget.preview,
                                      readOnly: _saving,
                                      expands: true,
                                      maxLines: null,
                                      textAlignVertical: TextAlignVertical.top,
                                      style: textStyle,
                                      autocorrect: false,
                                      enableSuggestions: false,
                                      // The theme's outlined field border and fill do not belong on a full-window editor.
                                      decoration: const InputDecoration(
                                        border: InputBorder.none,
                                        enabledBorder: InputBorder.none,
                                        focusedBorder: InputBorder.none,
                                        disabledBorder: InputBorder.none,
                                        filled: false,
                                        isCollapsed: true,
                                        contentPadding: EdgeInsets.fromLTRB(Space.sm, Space.xs, Space.sm, Space.xs),
                                      ),
                                      onChanged: _textChanged,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                  ),
                  if (_previewMarkdown)
                    ListenableBuilder(listenable: _document, builder: (context, _) => MarkdownPreview(_value))
                  else
                    const SizedBox.shrink(),
                ],
              ),
            ),
            divider,
            SizedBox(
              height: Space.xl,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.md),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          status ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: (toolError != null || _error != null) && !_saving
                              ? small?.copyWith(color: scheme.error)
                              : small,
                        ),
                      ),
                    ),
                    ListenableBuilder(
                      listenable: _document,
                      builder: (context, _) {
                        if (_large?.position case (final line, final column)) {
                          return Text(l.editCursorPosition(line, column), style: small);
                        }
                        final offset = _text.selection.isValid ? _text.selection.extentOffset : 0;
                        final line = _lineOf(offset);
                        return Text(l.editCursorPosition(line, offset - _lineStarts[line - 1] + 1), style: small);
                      },
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Line numbers beside the editor, placed from the editor's own layout so wrapped lines keep theirs.
class _LineGutter extends StatefulWidget {
  const _LineGutter({
    required this.text,
    required this.scroll,
    required this.style,
    required this.current,
    required this.lineStarts,
    required this.lineOf,
    required this.editor,
  });

  final TextEditingController text;
  final ScrollController scroll;
  final TextStyle style, current;
  final List<int> Function() lineStarts;
  final int Function(int offset) lineOf;
  final EditableTextState? Function() editor;

  @override
  State<_LineGutter> createState() => _LineGutterState();
}

class _LineGutterState extends State<_LineGutter> {
  final _key = GlobalKey();
  var _scaler = TextScaler.noScaling;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.text,
    builder: (context, _) {
      final digits = math.max(2, '${widget.lineStarts().length}'.length);
      _scaler = MediaQuery.textScalerOf(context);
      final sample = TextPainter(
        text: TextSpan(text: '0' * digits, style: widget.style),
        textDirection: TextDirection.ltr,
        textScaler: _scaler,
      )..layout();
      final width = sample.width + Space.md + Space.sm;
      sample.dispose();
      return ExcludeSemantics(
        child: SizedBox(
          width: width,
          child: CustomPaint(key: _key, painter: _GutterPainter(this, Listenable.merge([widget.text, widget.scroll]))),
        ),
      );
    },
  );
}

class _GutterPainter extends CustomPainter {
  _GutterPainter(this.gutter, Listenable repaint) : super(repaint: repaint);

  final _LineGutterState gutter;

  @override
  void paint(Canvas canvas, Size size) {
    final widget = gutter.widget;
    final render = widget.editor()?.renderEditable;
    final box = gutter._key.currentContext?.findRenderObject();
    if (render == null || box is! RenderBox || !render.attached || !render.hasSize || !box.attached) return;
    final top = box.globalToLocal(render.localToGlobal(Offset.zero)).dy;
    final starts = widget.lineStarts();
    final text = widget.text;
    final current = widget.lineOf(text.selection.isValid ? text.selection.extentOffset : 0) - 1;
    final textLength = text.text.length;
    Rect caret(int line) => render.getLocalRectForCaret(TextPosition(offset: math.min(starts[line], textLength)));
    var lo = 0, hi = starts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (caret(mid).bottom < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(0, math.max(0, top), size.width, math.min(size.height, top + render.size.height)));
    for (var line = lo; line < starts.length; line++) {
      final rect = caret(line);
      if (rect.top > render.size.height) break;
      final number = TextPainter(
        text: TextSpan(text: '${line + 1}', style: line == current ? widget.current : widget.style),
        textDirection: TextDirection.ltr,
        textScaler: gutter._scaler,
      )..layout();
      number.paint(canvas, Offset(size.width - Space.md - number.width, top + rect.center.dy - number.height / 2));
      number.dispose();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GutterPainter old) => true;
}
