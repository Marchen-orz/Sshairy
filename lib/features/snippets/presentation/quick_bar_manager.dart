import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/dialog.dart';
import '../../../design/controls.dart';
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

  void _reorder(int from, int to) {
    final items = [..._items];
    items.insert(to, items.removeAt(from));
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

  Widget _itemCard(BuildContext context, QuickBarItem item, int index, Snippet? snippet) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final recording = _recordingId == item.snippetId;
    final keys = item.shortcut == null ? null : ShortcutBinding.parse(item.shortcut!)?.label();
    const compact = VisualDensity(horizontal: -4, vertical: -4);
    return Padding(
      key: ValueKey(item.snippetId),
      padding: const EdgeInsets.only(bottom: Space.xs),
      child: Container(
        padding: const EdgeInsets.fromLTRB(Space.xs, Space.xs, Space.xs, Space.sm),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(Radii.control),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                ReorderableDragStartListener(
                  index: index,
                  enabled: !_editing,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Space.xs),
                      child: Icon(Icons.drag_indicator, size: 16, color: scheme.onSurfaceVariant),
                    ),
                  ),
                ),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          snippet?.label ?? l.quickBarMissingSnippet,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(color: snippet == null ? scheme.error : null),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Flexible(
                        child: Text(
                          snippet?.text.replaceAll('\n', ' ↵ ') ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: mono(context, theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: l.edit,
                  visualDensity: compact,
                  onPressed: _editing || _saving || snippet == null
                      ? null
                      : () => _runEdit(() async {
                          await showSideDrawer<Snippet>(
                            context,
                            (_) => SnippetEditor(snippet, keySequence: item.sendMode == QuickBarSendMode.sequence),
                          );
                        }),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                ),
                IconButton(
                  tooltip: l.quickBarRemove,
                  visualDensity: compact,
                  onPressed: _editing ? null : () => _remove(item),
                  icon: const Icon(Icons.close, size: 16),
                ),
              ],
            ),
            const SizedBox(height: Space.xs),
            Padding(
              padding: const EdgeInsets.only(left: Space.xl),
              child: Row(
                children: [
                  AppSegmented<QuickBarSendMode>(
                    segments: {
                      QuickBarSendMode.text: l.quickBarModeTextShort,
                      QuickBarSendMode.sequence: l.quickBarModeSequenceShort,
                    },
                    tooltips: {
                      QuickBarSendMode.text: l.quickBarModeText,
                      QuickBarSendMode.sequence: l.quickBarModeSequence,
                    },
                    selected: item.sendMode,
                    onChanged: _editing || snippet == null ? null : (value) => _changeMode(item, value),
                  ),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (keys != null && !recording)
                          IconButton(
                            tooltip: l.quickBarClearShortcut,
                            visualDensity: compact,
                            onPressed: _editing ? null : () => _setShortcut(item, null),
                            icon: const Icon(Icons.backspace_outlined, size: 14),
                          ),
                        Flexible(
                          child: Focus(
                            focusNode: recording ? _captureFocus : null,
                            onKeyEvent: recording ? (node, event) => _captureKey(node, event, item) : null,
                            child: _withTooltip(
                              keys == null || recording ? null : l.quickBarChangeShortcut,
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  visualDensity: compact,
                                  minimumSize: const Size(0, 30),
                                  padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                                  foregroundColor: recording
                                      ? scheme.primary
                                      : (keys == null ? null : scheme.onSurface),
                                  side: BorderSide(color: recording ? scheme.primary : scheme.outlineVariant),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Radii.pill)),
                                ),
                                onPressed: _editing || snippet == null
                                    ? null
                                    : recording
                                    ? _captureFocus.requestFocus
                                    : () => _startCapture(item),
                                icon: const Icon(Icons.keyboard_alt_outlined, size: 15),
                                label: Text(
                                  recording ? l.quickBarPressShortcut : keys ?? l.quickBarSetShortcut,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: keys != null && !recording ? mono(context, theme.textTheme.labelMedium) : null,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_captureError != null && recording)
              Padding(
                padding: const EdgeInsets.only(left: Space.xl, top: Space.xs),
                child: Text(_captureError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
              ),
          ],
        ),
      ),
    );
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
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: items.length,
              onReorderItem: _reorder,
              itemBuilder: (context, index) =>
                  _itemCard(context, items[index], index, snippets[items[index].snippetId]),
            ),
          ),
        const SizedBox(height: Space.sm),
        if (_saveError != null) Text(_saveError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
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

Widget _withTooltip(String? message, Widget child) => message == null ? child : Tooltip(message: message, child: child);
