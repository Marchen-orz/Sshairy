import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/dialog.dart';
import '../../../design/side_drawer.dart';
import '../../../design/theme.dart';
import '../../../foundation/shortcuts.dart';
import '../../../l10n/app_localizations.dart';
import '../../settings/api.dart';
import '../application/snippets.dart';
import '../domain/key_sequence.dart';
import '../domain/snippet.dart';
import 'snippets_panel.dart';

class QuickBarManager extends ConsumerStatefulWidget {
  const QuickBarManager({super.key});

  @override
  ConsumerState<QuickBarManager> createState() => _QuickBarManagerState();
}

class _QuickBarManagerState extends ConsumerState<QuickBarManager> {
  final _captureFocus = FocusNode(debugLabel: 'Quick bar shortcut capture');
  String? _recordingId;
  String? _captureError;
  List<QuickBarItem>? _draft;
  bool _editing = false;
  bool _saving = false;
  String? _saveError;

  @override
  void dispose() {
    _captureFocus.dispose();
    super.dispose();
  }

  QuickBarConfig get _config => ref.read(settingsProvider).get(SettingKeys.quickBar);
  List<QuickBarItem> get _items => _draft ??= List.of(_config.items);

  void _updateItems(List<QuickBarItem> items) {
    setState(() {
      _draft = List.of(items);
      _captureError = null;
      _saveError = null;
    });
  }

  Future<void> _save() async {
    if (_saving || _editing) return;
    final l = AppLocalizations.of(context);
    try {
      final snippets = ref.read(snippetsProvider.notifier);
      for (final item in _items) {
        final snippet = snippets.byId(item.snippetId);
        if (item.sendMode == QuickBarSendMode.sequence && snippet != null) decodeKeySequence(snippet.text);
      }
    } on FormatException {
      setState(() => _saveError = l.quickBarInvalidSequence);
      return;
    }
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      await ref.read(settingsProvider.notifier).set(SettingKeys.quickBar, _config.copyWith(items: _items));
      if (mounted) Navigator.pop(context);
    } on Object {
      if (mounted) setState(() => _saveError = l.quickBarSaveFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _cancel() => Navigator.pop(context);

  Future<void> _runEdit(Future<void> Function() edit) async {
    if (_editing) return;
    setState(() => _editing = true);
    try {
      await edit();
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  Future<void> _create() async {
    final snippet = await showSideDrawer<Snippet>(context, (_) => const SnippetEditor(null, keySequence: true));
    if (snippet == null || !mounted || _items.any((item) => item.snippetId == snippet.id)) return;
    _updateItems([..._items, QuickBarItem(snippetId: snippet.id, sendMode: QuickBarSendMode.sequence)]);
  }

  Future<void> _addExisting() async {
    final snippets = ref.read(snippetsProvider);
    final available = snippets.where((snippet) => !_items.any((item) => item.snippetId == snippet.id)).toList();
    if (available.isEmpty) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).quickBarNoSavedSnippets)));
      return;
    }
    final l = AppLocalizations.of(context);
    final selected = await showAppDialog<Snippet>(
      context: context,
      builder: (context) => AppDialog(
        title: Text(l.quickBarChooseSnippet),
        content: SizedBox(
          width: 360,
          height: 320,
          child: ListView.builder(
            itemCount: available.length,
            itemBuilder: (context, index) {
              final snippet = available[index];
              return ListTile(
                dense: true,
                title: Text(snippet.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(snippet.text.replaceAll('\n', ' ↵ '), maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.pop(context, snippet),
              );
            },
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel))],
      ),
    );
    if (selected == null || !mounted) return;
    _updateItems([..._items, QuickBarItem(snippetId: selected.id)]);
  }

  void _changeMode(QuickBarItem item, QuickBarSendMode mode) => _updateItems([
    for (final current in _items)
      if (current.snippetId == item.snippetId) current.copyWith(sendMode: mode) else current,
  ]);

  void _setShortcut(QuickBarItem item, String? shortcut) => _updateItems([
    for (final current in _items)
      if (current.snippetId == item.snippetId)
        current.copyWith(shortcut: shortcut, clearShortcut: shortcut == null)
      else
        current,
  ]);

  void _move(int index, int delta) {
    final items = [..._items];
    final target = index + delta;
    if (target < 0 || target >= items.length) return;
    final item = items.removeAt(index);
    items.insert(target, item);
    _updateItems(items);
  }

  void _remove(QuickBarItem item) =>
      _updateItems(_items.where((current) => current.snippetId != item.snippetId).toList());

  void _startCapture(QuickBarItem item) {
    setState(() {
      _recordingId = item.snippetId;
      _captureError = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _recordingId == item.snippetId) _captureFocus.requestFocus();
    });
  }

  KeyEventResult _captureKey(FocusNode _, KeyEvent event, QuickBarItem item) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      setState(() => _recordingId = null);
      return KeyEventResult.handled;
    }
    if ((event.logicalKey == LogicalKeyboardKey.backspace || event.logicalKey == LogicalKeyboardKey.delete) &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        !HardwareKeyboard.instance.isMetaPressed) {
      setState(() => _recordingId = null);
      _setShortcut(item, null);
      return KeyEventResult.handled;
    }
    final binding = ShortcutBinding.fromEvent(event);
    if (binding == null) return KeyEventResult.handled;
    if (!binding.control && !binding.alt && !binding.meta) {
      setState(() => _captureError = AppLocalizations.of(context).quickBarShortcutNeedsModifier);
      return KeyEventResult.handled;
    }
    final settings = ref.read(settingsProvider);
    final reserved = AppShortcuts.conflictWithAny(settings.shortcuts, binding);
    final duplicate = _items.any(
      (other) =>
          other.snippetId != item.snippetId &&
          ShortcutBinding.parse(other.shortcut ?? '')?.encode() == binding.encode(),
    );
    if (reserved != null || duplicate) {
      setState(
        () => _captureError = AppLocalizations.of(context).quickBarShortcutConflict(
          reserved == null
              ? AppLocalizations.of(context).quickBarTitle
              : AppLocalizations.of(context).quickBarAppShortcuts,
        ),
      );
      return KeyEventResult.handled;
    }
    setState(() => _recordingId = null);
    _setShortcut(item, binding.encode());
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final snippets = {for (final snippet in ref.watch(snippetsProvider)) snippet.id: snippet};
    final config = ref.watch(settingsProvider).get(SettingKeys.quickBar);
    final items = _draft ??= List.of(config.items);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l.quickBarTitle, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: Space.xs),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: Space.xs,
              runSpacing: Space.xs,
              children: [
                TextButton.icon(
                  onPressed: _editing ? null : () => _runEdit(_addExisting),
                  icon: const Icon(Icons.add_link, size: 16),
                  label: Text(l.quickBarAddExisting),
                ),
                FilledButton.tonalIcon(
                  onPressed: _editing ? null : () => _runEdit(_create),
                  icon: const Icon(Icons.add, size: 16),
                  label: Text(l.quickBarAdd),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: Space.sm),
        if (items.isEmpty)
          Expanded(child: Center(child: Text(l.quickBarEmpty)))
        else
          Expanded(
            child: ListView.separated(
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: Space.xs),
              itemBuilder: (context, index) {
                final item = items[index];
                final snippet = snippets[item.snippetId];
                return Container(
                  key: ValueKey(item.snippetId),
                  padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(Radii.control),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              snippet?.label ?? l.quickBarMissingSnippet,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          IconButton(
                            tooltip: l.edit,
                            onPressed: _editing || _saving || snippet == null
                                ? null
                                : () => _runEdit(() async {
                                    await showSideDrawer<Snippet>(
                                      context,
                                      (_) => SnippetEditor(
                                        snippet,
                                        keySequence: item.sendMode == QuickBarSendMode.sequence,
                                      ),
                                    );
                                  }),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.edit_outlined, size: 16),
                          ),
                          IconButton(
                            tooltip: l.quickBarMoveUp,
                            onPressed: _editing || index == 0 ? null : () => _move(index, -1),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.arrow_upward, size: 16),
                          ),
                          IconButton(
                            tooltip: l.quickBarMoveDown,
                            onPressed: _editing || index == items.length - 1 ? null : () => _move(index, 1),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.arrow_downward, size: 16),
                          ),
                          IconButton(
                            tooltip: l.quickBarRemove,
                            onPressed: _editing ? null : () => _remove(item),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.close, size: 16),
                          ),
                        ],
                      ),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: DropdownButtonHideUnderline(
                              child: DropdownButton<QuickBarSendMode>(
                                value: item.sendMode,
                                isDense: true,
                                items: [
                                  DropdownMenuItem(value: QuickBarSendMode.text, child: Text(l.quickBarModeText)),
                                  DropdownMenuItem(
                                    value: QuickBarSendMode.sequence,
                                    child: Text(l.quickBarModeSequence),
                                  ),
                                ],
                                onChanged: _editing || snippet == null
                                    ? null
                                    : (value) {
                                        if (value != null) _changeMode(item, value);
                                      },
                              ),
                            ),
                          ),
                          Row(
                            children: [
                              if (_recordingId == item.snippetId)
                                Expanded(
                                  child: Focus(
                                    focusNode: _captureFocus,
                                    onKeyEvent: (node, event) => _captureKey(node, event, item),
                                    child: OutlinedButton(
                                      onPressed: null,
                                      child: Text(
                                        l.quickBarPressShortcut,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                )
                              else ...[
                                Expanded(
                                  child: Text(
                                    item.shortcut ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context).textTheme.labelSmall,
                                  ),
                                ),
                                if (item.shortcut != null)
                                  IconButton(
                                    tooltip: l.quickBarClearShortcut,
                                    onPressed: _editing ? null : () => _setShortcut(item, null),
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(Icons.backspace_outlined, size: 15),
                                  ),
                                TextButton.icon(
                                  onPressed: _editing || snippet == null ? null : () => _startCapture(item),
                                  icon: const Icon(Icons.keyboard_alt_outlined, size: 16),
                                  label: Text(item.shortcut == null ? l.quickBarSetShortcut : l.quickBarChangeShortcut),
                                ),
                              ],
                            ],
                          ),
                          if (_captureError != null && _recordingId == item.snippetId)
                            Padding(
                              padding: const EdgeInsets.only(top: Space.xs),
                              child: Text(_captureError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                            ),
                        ],
                      ),
                      if (item.sendMode == QuickBarSendMode.sequence && snippet != null)
                        Padding(
                          padding: const EdgeInsets.only(top: Space.xs),
                          child: Text(l.quickBarSequenceHint, style: Theme.of(context).textTheme.bodySmall),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        const SizedBox(height: Space.sm),
        if (_saveError != null) Text(_saveError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        Text(l.quickBarSnippetSaveNote, style: Theme.of(context).textTheme.bodySmall),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(onPressed: _editing || _saving ? null : _cancel, child: Text(l.cancel)),
            const SizedBox(width: Space.sm),
            FilledButton(onPressed: _editing || _saving ? null : _save, child: Text(l.save)),
          ],
        ),
      ],
    );
  }
}
