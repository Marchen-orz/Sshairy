import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/menu.dart';
import '../../../design/side_drawer.dart';
import '../../../design/theme.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/shortcuts.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../../settings/api.dart';
import '../../terminal/api.dart';
import '../application/snippets.dart';
import '../domain/key_sequence.dart';
import '../domain/snippet.dart';
import '../domain/snippet_tree.dart';
import 'key_recording.dart';

const _compact = VisualDensity(horizontal: -4, vertical: -4);

enum _FolderAction { newSubgroup, rename, dissolve }

String? _shortcutLabel(String? encoded) => encoded == null ? null : ShortcutBinding.parse(encoded)?.label();

/// The snippet library, which also manages the desktop quick bar: pins, their order and snippet keys.
class SnippetsPanel extends ConsumerStatefulWidget {
  const SnippetsPanel({super.key});
  @override
  ConsumerState<SnippetsPanel> createState() => _SnippetsPanelState();
}

class _SnippetsPanelState extends ConsumerState<SnippetsPanel> {
  String _query = '';
  String? _busy;
  CancellationToken? _insertion;
  bool _treeView = true;
  final Map<String, bool> _expandedOverrides = {};

  bool _isFolderExpandedUnfiltered(SnippetFolder folder, {required bool collapsedByDefault}) =>
      _expandedOverrides[folder.pathKey] ?? (!collapsedByDefault && folder.depth == 0);

  bool _isFolderExpanded(SnippetFolder folder, {required bool collapsedByDefault}) =>
      _query.trim().isNotEmpty || _isFolderExpandedUnfiltered(folder, collapsedByDefault: collapsedByDefault);

  void _expandPath(List<String> tags) {
    final segments = normalizedSnippetTags(tags);
    if (segments.isEmpty) return;
    setState(() {
      final pathParts = <String>[];
      for (final segment in segments) {
        pathParts.add(segment);
        _expandedOverrides[pathParts.join('\x00')] = true;
      }
    });
  }

  @override
  void dispose() {
    _insertion?.cancel();
    super.dispose();
  }

  Snippets get _snippets => ref.read(snippetsProvider.notifier);

  void _notify(String message) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));

  Future<void> _edit([Snippet? snippet, List<String> initialTags = const []]) async {
    final saved = await showSideDrawer<Snippet>(context, (_) => SnippetEditor(snippet, initialTags: initialTags));
    if (saved != null && mounted && saved.tags.isNotEmpty) {
      _expandPath(saved.tags);
    }
  }

  Future<List<String>?> _promptGroupPath({
    required String title,
    String? prefix,
    String initial = '',
    required String confirmLabel,
  }) => showAppDialog<List<String>>(
    context: context,
    builder: (context) => _GroupPathDialog(title: title, prefix: prefix, initial: initial, confirmLabel: confirmLabel),
  );

  Future<void> _createGroup([List<String> parent = const []]) async {
    final l = AppLocalizations.of(context);
    final segments = await _promptGroupPath(
      title: parent.isEmpty ? l.newGroup : l.snippetNewSubgroup,
      prefix: parent.isEmpty ? null : formatSnippetGroupPath(parent),
      confirmLabel: l.snippetGroupCreateAndAdd,
    );
    if (segments == null || segments.isEmpty || !mounted) return;
    final fullPath = {...normalizedSnippetTags(parent), ...segments}.toList();
    await _edit(null, fullPath);
  }

  Future<void> _renameGroup(SnippetFolder folder) async {
    final l = AppLocalizations.of(context);
    final nextPath = await _promptGroupPath(
      title: l.rename,
      initial: formatSnippetGroupPath(folder.path),
      confirmLabel: l.save,
    );
    if (nextPath == null || nextPath.isEmpty || !mounted) return;
    if (formatSnippetGroupPath(nextPath) == formatSnippetGroupPath(folder.path)) return;
    try {
      await _snippets.renameGroup(folder.path, nextPath);
      if (mounted) _expandPath(nextPath);
    } on Object {
      if (mounted) _notify(l.snippetSaveFailed);
    }
  }

  Future<void> _dissolveGroup(SnippetFolder folder) async {
    final l = AppLocalizations.of(context);
    final yes = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(l.snippetDissolveGroupConfirm(formatSnippetGroupPath(folder.path))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.dissolveGroup)),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    try {
      await _snippets.dissolveGroup(folder.path);
    } on Object {
      if (mounted) _notify(l.snippetSaveFailed);
    }
  }

  /// Inserts or sends [snippet]; closes the panel once it reached the terminal.
  Future<void> _deliver(Snippet snippet, Future<InsertResult> Function(CancellationToken cancel) action) async {
    if (_busy != null) return;
    final l = AppLocalizations.of(context);
    final cancel = CancellationToken();
    _insertion = cancel;
    final route = ModalRoute.of(context);
    setState(() => _busy = snippet.id);
    try {
      final result = await action(cancel);
      if (!mounted) return;
      if (result == InsertResult.sent) {
        if (route?.isCurrent ?? false) Navigator.pop(context);
      } else if (result != InsertResult.rejected && result != InsertResult.cancelled) {
        _notify(l.snippetUnavailable);
      }
    } on FormatException {
      if (mounted) _notify(l.quickBarInvalidSequence);
    } finally {
      if (identical(_insertion, cancel)) _insertion = null;
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _delete(Snippet snippet) async {
    final l = AppLocalizations.of(context);
    final yes = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(l.deleteOne(snippet.label)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.delete)),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    try {
      await _snippets.delete(snippet.id);
    } on Object {
      if (mounted) _notify(l.snippetSaveFailed);
    }
  }

  Future<void> _writeBar(QuickBarConfig Function(QuickBarConfig bar) change) async {
    final l = AppLocalizations.of(context);
    final settings = ref.read(settingsProvider.notifier);
    try {
      await settings.set(SettingKeys.quickBar, change(ref.read(settingsProvider).get(SettingKeys.quickBar)));
    } on Object {
      if (mounted) _notify(l.snippetSaveFailed);
    }
  }

  void _togglePin(Snippet snippet, QuickBarConfig bar) {
    final pinned = bar.isPinned(snippet.id);
    if (!pinned && bar.full) {
      _notify(AppLocalizations.of(context).quickBarFull(QuickBarConfig.maxPinned));
      return;
    }
    _writeBar((bar) => bar.withPin(snippet.id, !pinned));
  }

  /// Reorders the visible pins; pins whose snippet is gone drop out with the write.
  void _reorder(List<Snippet> pinned, int from, int to) {
    final ids = [for (final snippet in pinned) snippet.id];
    ids.insert(to, ids.removeAt(from));
    _writeBar((bar) => bar.copyWith(pinned: ids));
  }

  Widget _folderRow(SnippetFolder folder, {required bool expanded}) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final indent = (folder.depth.clamp(0, 4)) * 14.0;
    final searching = _query.trim().isNotEmpty;
    return Padding(
      key: ValueKey('snippet-folder-${folder.pathKey}'),
      padding: EdgeInsets.only(left: indent, bottom: Space.xs),
      child: ListRowSurface(
        borderRadius: BorderRadius.circular(Radii.control),
        enabled: !searching,
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.control),
          onTap: searching ? null : () => setState(() => _expandedOverrides[folder.pathKey] = !expanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(Space.xs, 4, Space.xs, 4),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: expanded ? .25 : 0,
                  duration: Motion.of(context, Motion.normal),
                  curve: Motion.move,
                  child: Icon(AppIcons.chevron_right, size: 16, color: scheme.onSurfaceVariant),
                ),
                const SizedBox(width: Space.xs),
                Icon(
                  expanded ? AppIcons.folder_open_outlined : AppIcons.folder_outlined,
                  size: 15,
                  color: scheme.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    folder.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge,
                  ),
                ),
                const SizedBox(width: Space.sm),
                Text(
                  '${folder.totalCount}',
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(width: Space.xs),
                IconButton(
                  key: ValueKey('snippet-folder-add-${folder.pathKey}'),
                  tooltip: l.newSnippet,
                  visualDensity: _compact,
                  onPressed: () => _edit(null, folder.path),
                  icon: Icon(AppIcons.add, size: 15, color: scheme.onSurfaceVariant),
                ),
                AppMenuButton<_FolderAction>(
                  key: ValueKey('snippet-folder-menu-${folder.pathKey}'),
                  tooltip: l.more,
                  items: () => [
                    AppMenuItem(
                      value: _FolderAction.newSubgroup,
                      label: l.snippetNewSubgroup,
                      icon: AppIcons.create_new_folder_outlined,
                    ),
                    AppMenuItem(
                      value: _FolderAction.rename,
                      label: l.rename,
                      icon: AppIcons.drive_file_rename_outline,
                    ),
                    const AppMenuDivider(),
                    AppMenuItem(
                      value: _FolderAction.dissolve,
                      label: l.dissolveGroup,
                      icon: AppIcons.folder_off_outlined,
                      destructive: true,
                    ),
                  ],
                  onSelected: (action) => switch (action) {
                    _FolderAction.newSubgroup => _createGroup(folder.path),
                    _FolderAction.rename => _renameGroup(folder),
                    _FolderAction.dissolve => _dissolveGroup(folder),
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(AppIcons.more_horiz, size: 15, color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _card(
    Snippet snippet,
    QuickBarConfig bar, {
    required bool desktop,
    int? dragIndex,
    double indent = 0,
    bool showTags = true,
  }) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final pinned = bar.isPinned(snippet.id);
    final shortcut = desktop ? _shortcutLabel(bar.shortcuts[snippet.id]) : null;
    final busy = _busy != null;
    final preview = snippet.isKeys ? snippet.text : InsertPreview('', snippet.text, run: false).visibleText;
    final visibleTags = showTags && snippet.tags.isNotEmpty;
    final actionStyle = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: Space.md)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: WidgetStatePropertyAll(theme.textTheme.labelMedium),
    );
    final cardFill = tokens.glass
        ? (dark ? Colors.white.withValues(alpha: .06) : scheme.surface.withValues(alpha: .72))
        : tokens.layered
        ? tokens.raisedFill.first
        : scheme.surfaceContainerLow;
    final cardBorder = tokens.glass
        ? (dark ? Colors.white.withValues(alpha: .12) : scheme.outlineVariant.withValues(alpha: .55))
        : scheme.outlineVariant.withValues(alpha: dark ? .5 : .7);
    final contentLeft = dragIndex == null ? 0.0 : Space.xl - Space.xs;
    return Padding(
      key: ValueKey(snippet.id),
      padding: EdgeInsets.only(left: indent, bottom: Space.sm),
      child: Container(
        padding: EdgeInsets.fromLTRB(dragIndex == null ? Space.md : Space.sm, Space.sm + 2, Space.sm + 2, Space.sm + 2),
        decoration: BoxDecoration(
          color: cardFill,
          borderRadius: BorderRadius.circular(tokens.glass ? 14 : Radii.card),
          border: Border.all(color: cardBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (dragIndex != null)
                  ReorderableDragStartListener(
                    index: dragIndex,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.grab,
                      child: Padding(
                        padding: const EdgeInsets.only(right: Space.xs),
                        child: Icon(AppIcons.drag_indicator, size: 16, color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                Expanded(
                  child: Text(
                    snippet.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: Space.xs),
                if (desktop)
                  IconButton(
                    key: ValueKey('pin-${snippet.id}'),
                    tooltip: pinned
                        ? l.quickBarUnpin
                        : bar.full
                        ? l.quickBarFull(QuickBarConfig.maxPinned)
                        : l.quickBarPin,
                    visualDensity: _compact,
                    onPressed: () => _togglePin(snippet, bar),
                    icon: Icon(
                      pinned ? AppIcons.push_pin : AppIcons.push_pin_outlined,
                      size: 15,
                      color: pinned
                          ? scheme.primary
                          : bar.full
                          ? scheme.onSurfaceVariant.withValues(alpha: .35)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                IconButton(
                  tooltip: l.edit,
                  visualDensity: _compact,
                  onPressed: () => _edit(snippet),
                  icon: Icon(AppIcons.edit_outlined, size: 15, color: scheme.onSurfaceVariant),
                ),
                IconButton(
                  tooltip: l.delete,
                  visualDensity: _compact,
                  onPressed: () => _delete(snippet),
                  icon: Icon(AppIcons.delete_outline, size: 15, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            const SizedBox(height: Space.xs + 2),
            Padding(
              padding: EdgeInsets.only(left: contentLeft),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 5),
                decoration: BoxDecoration(
                  color: scheme.onSurface.withValues(alpha: dark ? .06 : .04),
                  borderRadius: BorderRadius.circular(Radii.control),
                ),
                child: Text(
                  preview.replaceAll('\n', ' ↵ '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono(context, muted),
                ),
              ),
            ),
            const SizedBox(height: Space.sm),
            Padding(
              padding: EdgeInsets.only(left: contentLeft),
              child: Row(
                children: [
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          if (visibleTags) TextSpan(text: normalizedSnippetTags(snippet.tags).join(' / ')),
                          if (visibleTags && shortcut != null) const TextSpan(text: '   '),
                          if (shortcut != null) TextSpan(text: shortcut, style: mono(context, muted)),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: muted,
                    ),
                  ),
                  if (snippet.isKeys)
                    FilledButton.tonal(
                      style: actionStyle,
                      onPressed: busy
                          ? null
                          : () => _deliver(snippet, (cancel) => _snippets.send(snippet.id, cancel: cancel)),
                      child: Text(l.snippetSend),
                    )
                  else ...[
                    TextButton(
                      style: actionStyle,
                      onPressed: busy
                          ? null
                          : () =>
                                _deliver(snippet, (cancel) => _snippets.insert(snippet.id, run: true, cancel: cancel)),
                      child: Text(l.runSnippet),
                    ),
                    const SizedBox(width: Space.xs),
                    FilledButton.tonal(
                      style: actionStyle,
                      onPressed: busy
                          ? null
                          : () => _deliver(snippet, (cancel) => _snippets.insert(snippet.id, cancel: cancel)),
                      child: Text(l.insertSnippet),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final desktop = isDesktopPlatform;
    final all = ref.watch(snippetsProvider);
    final settings = ref.watch(settingsProvider);
    final bar = settings.get(SettingKeys.quickBar);
    final collapsedByDefault = settings.get(SettingKeys.snippetsCollapsedByDefault);
    final byId = {for (final snippet in all) snippet.id: snippet};
    // The quick bar is desktop only; pinned snippets lead in bar order and can be dragged while unfiltered.
    final pinned = [
      if (desktop)
        for (final id in bar.pinned)
          if (byId[id] case final snippet? when snippet.matches(_query)) snippet,
    ];
    final rest = all.where((s) => !pinned.contains(s) && s.matches(_query)).toList();
    final reorderable = _query.isEmpty && pinned.length > 1;
    final tree = _treeView && rest.isNotEmpty ? buildSnippetTree(rest) : null;
    final allFolders = tree == null ? const <SnippetFolder>[] : allSnippetFolders(tree);
    final allExpanded =
        allFolders.isNotEmpty &&
        allFolders.every((folder) => _isFolderExpandedUnfiltered(folder, collapsedByDefault: collapsedByDefault));
    final treeRows = tree == null
        ? const <SnippetTreeRow>[]
        : flattenSnippetTree(
            tree,
            isExpanded: (folder) => _isFolderExpanded(folder, collapsedByDefault: collapsedByDefault),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                autofocus: true,
                onChanged: (s) => setState(() => _query = s),
                decoration: InputDecoration(hintText: l.snippets, prefixIcon: Icon(AppIcons.search, size: 16)),
              ),
            ),
            const SizedBox(width: Space.xs),
            if (_treeView && allFolders.isNotEmpty)
              IconButton(
                key: const ValueKey('snippets-expand-collapse-all'),
                tooltip: allExpanded ? l.snippetsCollapseAll : l.snippetsExpandAll,
                onPressed: _query.trim().isNotEmpty
                    ? null
                    : () => setState(() {
                        final expand = !allExpanded;
                        for (final folder in allFolders) {
                          _expandedOverrides[folder.pathKey] = expand;
                        }
                      }),
                icon: Icon(allExpanded ? AppIcons.expand_less_rounded : AppIcons.expand_more_rounded, size: 16),
              ),
            IconButton(
              key: const ValueKey('snippets-view-toggle'),
              tooltip: _treeView ? l.snippetsFlatView : l.snippetsTreeView,
              onPressed: () => setState(() => _treeView = !_treeView),
              icon: Icon(_treeView ? AppIcons.view_list_outlined : AppIcons.folder_outlined, size: 16),
            ),
            IconButton(
              key: const ValueKey('snippets-new-group'),
              tooltip: l.newGroup,
              onPressed: () => _createGroup(),
              icon: Icon(AppIcons.create_new_folder_outlined, size: 16),
            ),
            IconButton(tooltip: l.newSnippet, onPressed: () => _edit(), icon: Icon(AppIcons.add, size: 16)),
            IconButton(
              tooltip: l.closePane,
              onPressed: () => Navigator.pop(context),
              icon: Icon(AppIcons.close, size: 16),
            ),
          ],
        ),
        const SizedBox(height: Space.md),
        Expanded(
          child: pinned.isEmpty && rest.isEmpty
              ? _query.isEmpty
                    ? BrandHint(pose: BrandPose.codingFocus, label: l.none)
                    : Center(child: Text(l.noMatches))
              : CustomScrollView(
                  slivers: [
                    SliverReorderableList(
                      itemCount: pinned.length,
                      onReorderItem: (from, to) => _reorder(pinned, from, to),
                      itemBuilder: (context, index) =>
                          _card(pinned[index], bar, desktop: desktop, dragIndex: reorderable ? index : null),
                    ),
                    if (pinned.isNotEmpty && rest.isNotEmpty)
                      const SliverToBoxAdapter(
                        child: Padding(padding: EdgeInsets.only(bottom: Space.sm), child: Divider()),
                      ),
                    if (_treeView)
                      SliverList.builder(
                        itemCount: treeRows.length,
                        itemBuilder: (context, index) => switch (treeRows[index]) {
                          SnippetFolderRow(:final folder, :final expanded) => _folderRow(folder, expanded: expanded),
                          SnippetItemRow(:final snippet, :final depth) => _card(
                            snippet,
                            bar,
                            desktop: desktop,
                            indent: (depth.clamp(0, 4)) * 14.0,
                            showTags: depth == 0,
                          ),
                        },
                      )
                    else
                      SliverList.builder(
                        itemCount: rest.length,
                        itemBuilder: (context, index) => _card(rest[index], bar, desktop: desktop),
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

Future<void> createSnippetFromSelection(BuildContext context, String text) async {
  await showSideDrawer<Snippet>(context, (_) => SnippetEditor(null, initialText: text));
}

class SnippetEditor extends ConsumerStatefulWidget {
  const SnippetEditor(this.snippet, {super.key, this.initialTags = const [], this.initialText});
  final String? initialText;
  final Snippet? snippet;
  final List<String> initialTags;
  @override
  ConsumerState<SnippetEditor> createState() => _SnippetEditorState();
}

class _SnippetEditorState extends ConsumerState<SnippetEditor> {
  late final _id = widget.snippet?.id ?? newId();
  late final _label = TextEditingController(text: widget.snippet?.label);
  late final _text = TextEditingController(text: widget.snippet?.text ?? widget.initialText);
  late final _tags = TextEditingController(text: formatSnippetGroupPath(widget.snippet?.tags ?? widget.initialTags));
  final _textFocus = FocusNode();
  final _groupFocus = FocusNode();
  final _recordFocus = FocusNode(debugLabel: 'Key sequence recorder');
  final _captureFocus = FocusNode(debugLabel: 'Snippet shortcut capture');
  late var _kind = widget.snippet?.kind ?? SnippetKind.text;
  late String? _shortcut = ref.read(settingsProvider).get(SettingKeys.quickBar).shortcuts[_id];
  bool _recording = false;
  bool _capturing = false;
  String? _captureError;
  bool _saving = false;
  String? _error;

  bool get _keys => _kind == SnippetKind.keys;

  @override
  void dispose() {
    _textFocus.dispose();
    _groupFocus.dispose();
    _recordFocus.dispose();
    _captureFocus.dispose();
    _label.dispose();
    _text.dispose();
    _tags.dispose();
    super.dispose();
  }

  void _insertVariable(String variable) {
    final value = _text.value;
    final selection = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    _text.value = TextEditingValue(
      text: value.text.replaceRange(selection.start, selection.end, variable),
      selection: TextSelection.collapsed(offset: selection.start + variable.length),
    );
    _textFocus.requestFocus();
  }

  void _toggleRecording() {
    setState(() => _recording = !_recording);
    if (_recording) {
      _recordFocus.requestFocus();
    } else {
      _textFocus.requestFocus();
    }
  }

  KeyEventResult _record(FocusNode _, KeyEvent event) {
    final bytes = recordedKeyBytes(event);
    if (bytes == null) return event is KeyUpEvent ? KeyEventResult.ignored : KeyEventResult.handled;
    final value = _text.value;
    final selection = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    final inserted = encodeKeySequence(bytes);
    _text.value = TextEditingValue(
      text: value.text.replaceRange(selection.start, selection.end, inserted),
      selection: TextSelection.collapsed(offset: selection.start + inserted.length),
    );
    return KeyEventResult.handled;
  }

  void _startCapture() {
    setState(() {
      _capturing = true;
      _captureError = null;
    });
    _captureFocus.requestFocus();
  }

  void _stopCapture([String? shortcut, bool clear = false]) => setState(() {
    _capturing = false;
    _captureError = null;
    if (shortcut != null || clear) _shortcut = shortcut;
  });

  KeyEventResult _captureKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final plain = !keyboard.isControlPressed && !keyboard.isAltPressed && !keyboard.isMetaPressed;
    if (event.logicalKey == LogicalKeyboardKey.escape && plain) {
      _stopCapture();
      return KeyEventResult.handled;
    }
    if ((event.logicalKey == LogicalKeyboardKey.backspace || event.logicalKey == LogicalKeyboardKey.delete) && plain) {
      _stopCapture(null, true);
      return KeyEventResult.handled;
    }
    final binding = ShortcutBinding.fromEvent(event);
    if (binding == null) return KeyEventResult.handled;
    final l = AppLocalizations.of(context);
    if (!binding.control && !binding.alt && !binding.meta) {
      setState(() => _captureError = l.quickBarShortcutNeedsModifier);
      return KeyEventResult.handled;
    }
    final settings = ref.read(settingsProvider);
    final encoded = binding.encode();
    final reserved = AppShortcuts.conflictWithAny(settings.shortcuts, binding) != null;
    final taken = settings
        .get(SettingKeys.quickBar)
        .shortcuts
        .entries
        .any((entry) => entry.key != _id && entry.value == encoded);
    if (reserved || taken) {
      setState(() => _captureError = l.quickBarShortcutConflict(reserved ? l.quickBarAppShortcuts : l.snippets));
      return KeyEventResult.handled;
    }
    _stopCapture(encoded);
    return KeyEventResult.handled;
  }

  bool _samePath(List<String> a, List<String> b) =>
      a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((v) => v);

  void _setTagPath(List<String> path) {
    final next = formatSnippetGroupPath(path);
    _tags.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  void _appendSublevelFor(List<String> path) {
    final normalized = normalizedSnippetTags(path);
    if (normalized.isEmpty) return;
    final next = '${formatSnippetGroupPath(normalized)}/';
    _tags.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _groupFocus.requestFocus();
  }

  void _appendSublevel() => _appendSublevelFor(parseSnippetGroupPath(_tags.text));

  Future<void> _save() async {
    if (_saving) return;
    final l = AppLocalizations.of(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_keys) decodeKeySequence(_text.text);
      final saved = Snippet(
        id: _id,
        label: _label.text.trim(),
        text: _text.text,
        tags: parseSnippetGroupPath(_tags.text),
        kind: _kind,
      );
      saved.validate();
      // The key goes first: a refused key leaves the snippet untouched, and a key for an unsaved snippet is inert.
      final bar = ref.read(settingsProvider).get(SettingKeys.quickBar);
      if (bar.shortcuts[_id] != _shortcut) {
        await ref.read(settingsProvider.notifier).set(SettingKeys.quickBar, bar.withShortcut(_id, _shortcut));
      }
      await ref.read(snippetsProvider.notifier).save(saved);
      if (mounted) Navigator.pop(context, saved);
    } on KeySequenceFormatException {
      if (mounted) setState(() => _error = l.quickBarInvalidSequence);
    } on ArgumentError {
      if (mounted) setState(() => _error = l.snippetInvalid);
    } on Object {
      if (mounted) setState(() => _error = l.snippetSaveFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _shortcutButton(AppLocalizations l, ThemeData theme) {
    final scheme = theme.colorScheme;
    final label = _shortcutLabel(_shortcut);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null && !_capturing)
          IconButton(
            tooltip: l.quickBarClearShortcut,
            visualDensity: _compact,
            onPressed: _saving ? null : () => _stopCapture(null, true),
            icon: Icon(AppIcons.backspace_outlined, size: 14),
          ),
        Flexible(
          child: Focus(
            focusNode: _captureFocus,
            onKeyEvent: _capturing ? _captureKey : null,
            onFocusChange: (focused) {
              if (!focused && _capturing) _stopCapture();
            },
            child: TextButton.icon(
              key: const ValueKey('snippet-shortcut'),
              style: TextButton.styleFrom(
                visualDensity: _compact,
                minimumSize: const Size(0, 30),
                padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                foregroundColor: _capturing ? scheme.primary : (label == null ? null : scheme.onSurface),
                side: BorderSide(color: _capturing ? scheme.primary : scheme.outlineVariant),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Radii.pill)),
              ),
              onPressed: _saving ? null : (_capturing ? _captureFocus.requestFocus : _startCapture),
              icon: Icon(AppIcons.keyboard_alt_outlined, size: 15),
              label: Text(
                _capturing ? l.quickBarPressShortcut : label ?? l.quickBarSetShortcut,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: label != null && !_capturing ? mono(context, theme.textTheme.labelMedium) : null,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    final error = scheme.error;
    final groupFolders = allSnippetFolders(buildSnippetTree(ref.watch(snippetsProvider)));
    return Column(
      key: const ValueKey('snippet-editor'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(top: Space.xs),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _label,
                  autofocus: true,
                  decoration: InputDecoration(labelText: l.label),
                ),
                const SizedBox(height: Space.md),
                Row(
                  children: [
                    AppSegmented<SnippetKind>(
                      segments: {SnippetKind.text: l.snippetKindText, SnippetKind.keys: l.snippetKindKeys},
                      selected: _kind,
                      onChanged: _saving || _recording
                          ? null
                          : (kind) => setState(() {
                              _kind = kind;
                              _error = null;
                            }),
                    ),
                    const SizedBox(width: Space.sm),
                    if (isDesktopPlatform)
                      Expanded(
                        child: Align(alignment: Alignment.centerRight, child: _shortcutButton(l, theme)),
                      ),
                  ],
                ),
                if (_captureError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.xs),
                    child: Text(
                      _captureError!,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodySmall?.copyWith(color: error),
                    ),
                  ),
                const SizedBox(height: Space.md),
                TextField(
                  controller: _text,
                  focusNode: _textFocus,
                  readOnly: _recording,
                  minLines: 5,
                  maxLines: 12,
                  style: _keys ? mono(context) : null,
                  decoration: InputDecoration(
                    labelText: l.snippetText,
                    helperText: !_keys
                        ? null
                        : _recording
                        ? l.quickBarRecording
                        : l.quickBarSequenceHint,
                    helperMaxLines: 3,
                    suffixIcon: !_keys
                        ? null
                        : Focus(
                            focusNode: _recordFocus,
                            onKeyEvent: _record,
                            onFocusChange: (focused) {
                              if (!focused && _recording) setState(() => _recording = false);
                            },
                            child: IconButton(
                              key: const ValueKey('record-key-sequence'),
                              tooltip: _recording ? l.quickBarStopRecording : l.quickBarRecord,
                              onPressed: _saving ? null : _toggleRecording,
                              color: _recording ? error : null,
                              icon: Icon(
                                _recording ? AppIcons.stop_circle_outlined : AppIcons.radio_button_checked,
                                size: 18,
                              ),
                            ),
                          ),
                  ),
                ),
                if (!_keys)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.xs),
                    child: Wrap(
                      spacing: Space.xs,
                      runSpacing: Space.xs,
                      children: [
                        for (final variable in const [r'${{clipboard}}', r'${{date}}', r'${{time}}'])
                          AppActionChip(
                            label: variable,
                            tooltip: l.snippetTemplateHint(variable),
                            onPressed: _saving ? null : () => _insertVariable(variable),
                          ),
                      ],
                    ),
                  ),
                const SizedBox(height: Space.lg),
                TextField(
                  key: const ValueKey('snippet-tags-field'),
                  controller: _tags,
                  focusNode: _groupFocus,
                  selectAllOnFocus: false,
                  decoration: InputDecoration(
                    labelText: l.group,
                    hintText: 'docker/compose',
                    helperText: l.snippetTagsHint,
                    helperMaxLines: 2,
                    suffixIcon: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _tags,
                      builder: (context, value, _) {
                        if (parseSnippetGroupPath(value.text).isEmpty) return const SizedBox.shrink();
                        return Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              key: const ValueKey('snippet-group-add-level'),
                              tooltip: l.snippetNewSubgroup,
                              visualDensity: _compact,
                              onPressed: _saving ? null : _appendSublevel,
                              icon: Icon(AppIcons.create_new_folder_outlined, size: 15),
                            ),
                            IconButton(
                              key: const ValueKey('snippet-group-clear'),
                              tooltip: l.snippetClearGroup,
                              visualDensity: _compact,
                              onPressed: _saving ? null : () => _setTagPath(const []),
                              icon: Icon(AppIcons.close, size: 15),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                if (groupFolders.isNotEmpty) ...[
                  const SizedBox(height: Space.sm),
                  Text(
                    l.snippetExistingGroups,
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: Space.xs),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _tags,
                    builder: (context, value, _) {
                      final currentTags = parseSnippetGroupPath(value.text);
                      return Container(
                        padding: const EdgeInsets.all(Space.xs),
                        decoration: BoxDecoration(
                          color: tokens.glass
                              ? (dark ? Colors.white.withValues(alpha: .04) : scheme.surface.withValues(alpha: .55))
                              : scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(tokens.glass ? 14 : Radii.control),
                          border: Border.all(
                            color: tokens.glass
                                ? (dark ? Colors.white.withValues(alpha: .1) : scheme.outlineVariant.withValues(alpha: .5))
                                : scheme.outlineVariant.withValues(alpha: .65),
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final folder in groupFolders)
                              Builder(
                                builder: (context) {
                                  final selected = _samePath(currentTags, folder.path);
                                  final indent = Space.xs + (folder.depth.clamp(0, 4)) * 16.0;
                                  return ListRowSurface(
                                    key: ValueKey('snippet-group-chip-${folder.pathKey}'),
                                    selected: selected,
                                    enabled: !_saving,
                                    borderRadius: BorderRadius.circular(Radii.control),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(Radii.control),
                                      onTap: _saving ? null : () => _setTagPath(selected ? const [] : folder.path),
                                      child: Padding(
                                        padding: EdgeInsets.fromLTRB(indent, 4, Space.xs, 4),
                                        child: Row(
                                          children: [
                                            Icon(
                                              folder.folders.isNotEmpty
                                                  ? AppIcons.folder_open_outlined
                                                  : AppIcons.folder_outlined,
                                              size: 15,
                                              color: selected ? scheme.primary : scheme.onSurfaceVariant,
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                folder.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall?.copyWith(
                                                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                                                  color: selected ? scheme.primary : scheme.onSurface,
                                                ),
                                              ),
                                            ),
                                            if (selected) ...[
                                              Icon(AppIcons.check_rounded, size: 15, color: scheme.primary),
                                              const SizedBox(width: Space.xs),
                                            ],
                                            Text(
                                              '${folder.totalCount}',
                                              style: theme.textTheme.labelSmall?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                            ),
                                            const SizedBox(width: 2),
                                            IconButton(
                                              key: ValueKey('snippet-group-sub-${folder.pathKey}'),
                                              tooltip: l.snippetNewSubgroup,
                                              visualDensity: _compact,
                                              onPressed: _saving ? null : () => _appendSublevelFor(folder.path),
                                              icon: Icon(
                                                AppIcons.create_new_folder_outlined,
                                                size: 14,
                                                color: scheme.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ],
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm),
                    child: Text(_error!, style: TextStyle(color: error)),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: Space.lg),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: Text(l.cancel)),
            const SizedBox(width: Space.sm),
            FilledButton(onPressed: _saving ? null : _save, child: Text(l.save)),
          ],
        ),
      ],
    );
  }
}

class _GroupPathDialog extends StatefulWidget {
  const _GroupPathDialog({required this.title, this.prefix, this.initial = '', required this.confirmLabel});

  final String title;
  final String? prefix;
  final String initial;
  final String confirmLabel;

  @override
  State<_GroupPathDialog> createState() => _GroupPathDialogState();
}

class _GroupPathDialogState extends State<_GroupPathDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final parsed = parseSnippetGroupPath(_controller.text);
    if (parsed.isEmpty) return;
    Navigator.pop(context, parsed);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final valid = parseSnippetGroupPath(value.text).isNotEmpty;
        return AppDialog(
          title: Text(widget.title),
          content: TextField(
            key: const ValueKey('snippet-group-dialog-field'),
            controller: _controller,
            autofocus: true,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: l.group,
              prefixText: widget.prefix == null ? null : '${widget.prefix}/',
              hintText: widget.prefix == null ? 'docker/compose' : 'compose',
              helperText: l.snippetTagsHint,
              helperMaxLines: 2,
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
            FilledButton(
              key: const ValueKey('snippet-group-dialog-confirm'),
              onPressed: valid ? _submit : null,
              child: Text(widget.confirmLabel),
            ),
          ],
        );
      },
    );
  }
}
