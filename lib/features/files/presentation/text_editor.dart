import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../design/dialog.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../application/text_editor.dart' show maxTextEditorBytes;
import '../domain/json_format.dart';
import '../domain/open_with.dart' show fileTypeKey;
import 'editor_highlight.dart';
import 'file_text.dart';

Future<void> showTextEditor(
  BuildContext context, {
  required String name,
  required String text,
  required Future<String?> Function(String) save,
  bool remote = false,
  bool pending = false,
}) async {
  await showAppDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _TextEditor(name: name, text: text, save: save, remote: remote, pending: pending),
  );
}

class _TextEditor extends StatefulWidget {
  const _TextEditor({
    required this.name,
    required this.text,
    required this.save,
    required this.remote,
    required this.pending,
  });

  final String name, text;
  final Future<String?> Function(String) save;
  final bool remote, pending;

  @override
  State<_TextEditor> createState() => _TextEditorState();
}

enum _ToolError { invalidJson, tooLarge }

class _TextEditorState extends State<_TextEditor> {
  late final _text = EditorTextController(widget.name, text: widget.text);
  late final _canFormat = fileTypeKey(widget.name) == 'ext:json';
  final _query = TextEditingController(), _replacement = TextEditingController();
  final _editorFocus = FocusNode(), _queryFocus = FocusNode();
  List<int> _matches = const [];
  int _active = -1;
  var _showFind = false, _showReplace = false;
  _ToolError? _toolError;
  late String _savedText = widget.text;
  late bool _pending = widget.pending;
  var _saving = false, _confirming = false, _saved = false;
  String? _error;

  bool get _dirty => _text.text != _savedText;
  bool get _canSave => !_saving && (_dirty || _error != null || _pending);

  @override
  void dispose() {
    _text.dispose();
    _query.dispose();
    _replacement.dispose();
    _editorFocus.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  void _openFind({bool replace = false}) {
    final selection = _text.selection;
    if (!_showFind && selection.isValid && !selection.isCollapsed) {
      final seed = selection.textInside(_text.text);
      if (seed.length <= 256 && !seed.contains('\n')) _query.text = seed;
    }
    _showFind = true;
    _showReplace = replace;
    _refreshMatches(at: _active < 0 ? 0 : _matches[_active], reveal: true);
    _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
    _queryFocus.requestFocus();
  }

  void _escape() {
    if (!_showFind) {
      _close();
      return;
    }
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
        ? query.allMatches(_text.text).map((match) => match.start).toList(growable: false)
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
    _refreshMatches(at: _text.selection.start);
  }

  void _applyEdit(String value, int caret, {bool reveal = false}) {
    _toolError = null;
    _text.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: caret.clamp(0, value.length)),
    );
    _refreshMatches(at: caret, reveal: reveal);
  }

  void _replace({required bool all}) {
    if (_saving || _active < 0) return;
    final before = _text.text;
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
      final formatted = formatEditorJson(_text.text, maxLength: maxTextEditorBytes);
      if (formatted == null) {
        setState(() => _toolError = _ToolError.tooLarge);
        return;
      }
      if (formatted != _text.text) _applyEdit(formatted, _text.selection.start);
      _editorFocus.requestFocus();
    } on FormatException {
      setState(() => _toolError = _ToolError.invalidJson);
    }
  }

  Widget _tool(String label, IconData icon, VoidCallback? action) => IconButton(
    tooltip: label,
    visualDensity: VisualDensity.compact,
    onPressed: action,
    icon: Icon(icon, size: Space.lg),
  );

  Widget _findBar(AppLocalizations l) => Column(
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
          _tool(l.previous, Icons.keyboard_arrow_up, _active < 0 ? null : () => _moveMatch(-1)),
          _tool(l.next, Icons.keyboard_arrow_down, _active < 0 ? null : () => _moveMatch(1)),
          _tool(l.editCloseFind, Icons.close, _escape),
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
            _tool(l.replace, Icons.find_replace, _saving || _active < 0 ? null : () => _replace(all: false)),
            _tool(l.editReplaceAll, Icons.done_all, _saving || _active < 0 ? null : () => _replace(all: true)),
          ],
        ),
      const SizedBox(height: Space.sm),
    ],
  );

  Future<void> _save() async {
    if (!_canSave || _confirming) return;
    final value = _text.text;
    setState(() => _saving = true);
    try {
      final error = await widget.save(value);
      if (!mounted) return;
      setState(() {
        _savedText = value;
        _pending = error != null;
        _saved = error == null;
        _error = error == null ? null : fileErrorCode(AppLocalizations.of(context), error);
      });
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

  Future<void> _close() async {
    if (_saving || _confirming) return;
    if (_dirty) {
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
      if (!mounted || discard != true) return;
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final toolError = switch (_toolError) {
      _ToolError.invalidJson => l.editInvalidJson,
      _ToolError.tooLarge => l.editTextTooLarge,
      null => null,
    };
    final status = _saving
        ? (widget.remote ? l.esUploading : l.save)
        : toolError ?? _error ?? (_saved && !_dirty ? (widget.remote ? l.editSynced : l.mobileFileSaved) : null);
    return PopScope(
      canPop: !_dirty && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openFind,
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openFind,
          const SingleActivator(LogicalKeyboardKey.keyH, control: true): () => _openFind(replace: true),
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true, alt: true): () => _openFind(replace: true),
          const SingleActivator(LogicalKeyboardKey.escape): _escape,
        },
        child: AppDialog(
          width: 900,
          title: Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: widget.name,
                  child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
              _tool(l.find, Icons.search, _openFind),
              _tool(l.editReplaceWith, Icons.find_replace, () => _openFind(replace: true)),
              if (_canFormat) _tool(l.editFormatJson, Icons.format_align_left, _saving ? null : _format),
            ],
          ),
          content: SizedBox(
            height: MediaQuery.sizeOf(context).height * .65,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_showFind) _findBar(l),
                Expanded(
                  child: TextField(
                    controller: _text,
                    focusNode: _editorFocus,
                    autofocus: true,
                    readOnly: _saving,
                    expands: true,
                    maxLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    style: mono(context, theme.textTheme.bodyMedium),
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(border: OutlineInputBorder()),
                    onChanged: _textChanged,
                  ),
                ),
                if (status != null)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        status,
                        style: (toolError != null || _error != null) && !_saving
                            ? TextStyle(color: theme.colorScheme.error)
                            : null,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: _saving ? null : _close, child: Text(l.close)),
            FilledButton(onPressed: _canSave ? _save : null, child: Text(l.save)),
          ],
        ),
      ),
    );
  }
}
