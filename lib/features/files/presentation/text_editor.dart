import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../design/dialog.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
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

class _TextEditorState extends State<_TextEditor> {
  late final _text = TextEditingController(text: widget.text);
  late String _savedText = widget.text;
  late bool _pending = widget.pending;
  var _saving = false, _confirming = false, _saved = false;
  String? _error;

  bool get _dirty => _text.text != _savedText;
  bool get _canSave => !_saving && (_dirty || _error != null || _pending);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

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
    final status = _saving
        ? (widget.remote ? l.esUploading : l.save)
        : _error ?? (_saved && !_dirty ? (widget.remote ? l.editSynced : l.mobileFileSaved) : null);
    return PopScope(
      canPop: !_dirty && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
          const SingleActivator(LogicalKeyboardKey.escape): _close,
        },
        child: AppDialog(
          width: 900,
          title: Tooltip(
            message: widget.name,
            child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          content: SizedBox(
            height: MediaQuery.sizeOf(context).height * .65,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: TextField(
                    controller: _text,
                    autofocus: true,
                    readOnly: _saving,
                    expands: true,
                    maxLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    style: mono(context, theme.textTheme.bodyMedium),
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(border: OutlineInputBorder()),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                if (status != null)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        status,
                        style: _error != null && !_saving ? TextStyle(color: theme.colorScheme.error) : null,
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
