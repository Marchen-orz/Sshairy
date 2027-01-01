import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/dialog.dart';
import '../../../design/dock_panel.dart';
import '../../../design/double_click.dart';
import '../../../design/drop_preview.dart';
import '../../../design/icon_rail.dart';
import '../../../design/menu.dart';
import '../../../design/popup.dart';
import '../../../design/privacy.dart';
import '../../../design/side_drawer.dart';
import '../../../design/sidebar_frame.dart';
import '../../../design/text_prompt.dart';
import '../../../design/theme.dart';
import '../../../design/window_chrome.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/shortcuts.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../../../platform/file_drop.dart';
import '../../ai/api.dart';
import '../../connections/api.dart';
import '../../files/api.dart';
import '../../forwarding/api.dart';
import '../../hosts/api.dart';
import '../../link/api.dart';
import '../../logs/api.dart';
import '../../monitor/api.dart';
import '../../settings/api.dart';
import '../../snippets/api.dart';
import '../../terminal/api.dart';
import '../application/workspace.dart';
import '../domain/layout.dart';
import 'mobile_workspace.dart';
import 'split_view.dart';

part 'workspace_drag.dart';

/// The window (docs/UI.md): icon rail, title bar with tabs, and the page or terminal tab below.
class WorkspacePage extends ConsumerStatefulWidget {
  const WorkspacePage({super.key, required this.openPalette});

  final Future<void> Function(BuildContext context) openPalette;

  /// Ignores collapsed sizes (0×0 or Win32's iconic ~160×28 bar) so minimizing does not flip desktop breakpoints.
  static double effectiveWindowWidth(double previous, Size size) =>
      size.width >= 320 && size.height >= 200 ? size.width : previous;

  @override
  ConsumerState<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends ConsumerState<WorkspacePage> {
  /// Keeps each pane's state (focus, selection) when a split moves it to another place in the tree.
  final _paneKeys = <PaneId, GlobalKey>{};
  final _layoutKeys = <TabId, GlobalKey>{};
  final _paneFocus = <PaneId, FocusNode>{};
  var _overlayOpen = false;
  final _tabScroll = ScrollController();
  _TerminalDrag? _drag;
  WorkspaceState? _dragOrigin;
  var _dragCommitted = false;
  Timer? _tabHover;
  TabId? _hoverTab;
  late final OnKeyEventCallback _dragKeyHandler = _dragKey;

  /// The SFTP page connects nothing until first shown, then stays alive like a tab.
  var _filesBuilt = false;

  /// Which kind of page showed at the last build: host library, files or a terminal tab.
  int? _pageKind;
  var _agentOpen = false;
  final Set<String> _quickBarSending = {};
  CancellationToken? _quickBarInsertion;

  /// Shown at once and saved behind, like the files dock; a change through settings.patch is followed.
  late var _navigationExpanded = ref.read(settingsProvider).get(SettingKeys.navigationExpanded);
  late var _navigationWidth = ref.read(settingsProvider).get(SettingKeys.navigationWidth);
  late var _monitorWidth = ref.read(settingsProvider).get(SettingKeys.monitorWidth);
  // Below the wide breakpoint the monitor starts collapsed, opens on request and is not remembered.
  var _monitorOverlay = false;
  var _windowWidth = 0.0;
  final _surfaceKey = GlobalKey();

  BuildContext get _surfaceContext => _surfaceKey.currentContext ?? context;

  @override
  void initState() {
    super.initState();
    // Queued transfers and edits ask from whichever page is showing.
    ref.read(transfersProvider.notifier).ui = DialogTransferUi(context);
    _insertUi.confirm = _confirmInsert;
    // Rules marked to start with the app ask their host key and password questions from here.
    final forwards = ref.read(forwardsProvider.notifier);
    forwards.prompts = DialogPrompts(context);
    forwards.autoStart().ignore();
  }

  late final _insertUi = ref.read(terminalInsertUiProvider);
  late final ConfirmInsert _confirmInsert = _showInsertConfirmation;

  Future<String?> _showInsertConfirmation(InsertPreview preview) => confirmTerminalInsert(context, preview);

  Workspace get _workspace => ref.read(workspaceProvider.notifier);

  void _updateDrag(VoidCallback update) => setState(update);

  Future<void> _overlay(Future<void> Function() open) async {
    if (_overlayOpen) return;
    _overlayOpen = true;
    try {
      await open();
    } finally {
      _overlayOpen = false;
    }
  }

  void _flyout(WidgetBuilder builder, {double width = WorkspaceSize.flyout}) =>
      _overlay(() => showFlyout<void>(_surfaceContext, builder, width: width));

  void _openSettings() => _overlay(() => showSettingsDialog(_surfaceContext));
  void _openSnippets() => _flyout((_) => const SnippetsPanel());

  void _openForwarding() => _flyout((_) => const ForwardingPanel());
  void _openProxies() => _flyout((_) => const ProxyPanel());
  void _openLogs() => _flyout((_) => const LogsPanel());
  void _openPalette() => _overlay(() => widget.openPalette(_surfaceContext));
  void _openKeys() => _flyout((_) => const KeysPanel());
  void _openLink() => _flyout((_) => const LinkSettings(), width: WorkspaceSize.flyoutWide);
  void _openTrust() => _flyout((context) => SingleChildScrollView(child: trustSettingsSection.build(context)));

  /// Status of every session on [host], for the quick-connect list.
  Widget _hostStatus(Host host, Map<SessionId, TerminalSession> sessions) {
    final matching = sessions.values.where((s) => s.sshHost?.id == host.id).toList();
    return ListenableBuilder(
      listenable: Listenable.merge(matching),
      builder: (_, _) => SessionStatusIcon(
        matching.any((s) => s.status == SessionStatus.connected)
            ? SessionStatus.connected
            : matching.firstOrNull?.status ?? SessionStatus.idle,
      ),
    );
  }

  Future<void> _quickConnect(BuildContext button) async {
    final l = AppLocalizations.of(context);
    final shells = ref.read(localShellsProvider);
    final picked = await showAnchoredPopup<Object>(
      context: button,
      anchor: anchorOf(button),
      width: 300,
      maxHeight: 520,
      builder: (context) => PopupSurface(
        padding: const EdgeInsets.all(Space.xs),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SizedBox(
                height: 340,
                child: Consumer(
                  builder: (context, ref, _) => HostTree(
                    onConnect: (host) => Navigator.pop(context, host),
                    status: (host) => _hostStatus(host, ref.watch(terminalSessionsProvider)),
                  ),
                ),
              ),
            ),
            const Divider(height: Space.sm),
            Flexible(
              child: SingleChildScrollView(
                child: PopupKeys(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (shells.isEmpty)
                        Padding(padding: const EdgeInsets.all(Space.sm), child: Text(l.localShellsEmpty)),
                      for (final shell in shells)
                        PopupRow(
                          onTap: () => Navigator.pop(context, shell),
                          child: Row(
                            children: [
                              Icon(AppIcons.terminal, size: 16),
                              const SizedBox(width: Space.sm),
                              Expanded(child: Text(shell.name, overflow: TextOverflow.ellipsis)),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    switch (picked) {
      case Host():
        _workspace.openHost(picked);
      case LocalShell():
        _workspace.openLocal(picked);
    }
  }

  Map<AppShortcutAction, VoidCallback> get _shortcutActions => {
    AppShortcutAction.newConnection: () => _workspace.showVault(),
    AppShortcutAction.closeTab: () => _workspace.closeFocused(),
    AppShortcutAction.commandPalette: _openPalette,
    AppShortcutAction.togglePrivacyMode: _togglePrivacyMode,
    AppShortcutAction.toggleAgent: _toggleAgent,
    AppShortcutAction.settings: _openSettings,
    AppShortcutAction.nextTab: () => _workspace.cycle(1),
    AppShortcutAction.previousTab: () => _workspace.cycle(-1),
    AppShortcutAction.previousPane: () => _workspace.cyclePane(-1),
    AppShortcutAction.nextPane: () => _workspace.cyclePane(1),
  };

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final shortcuts = ref.read(settingsProvider).shortcuts;
    for (final entry in _shortcutActions.entries) {
      if (AppShortcuts.matches(shortcuts, entry.key, event)) {
        entry.value();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onQuickBarKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final settings = ref.read(settingsProvider);
    final snippets = ref.read(snippetsProvider.notifier);
    for (final MapEntry(key: id, value: shortcut) in settings.get(SettingKeys.quickBar).shortcuts.entries) {
      final binding = ShortcutBinding.parse(shortcut);
      if (binding == null || AppShortcuts.conflictWithAny(settings.shortcuts, binding) != null) continue;
      if (!binding.matches(event) || snippets.byId(id) == null) continue;
      if (event is KeyDownEvent) unawaited(_sendQuickBar(id));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _sendQuickBar(String id) async {
    if (_quickBarSending.isNotEmpty) return;
    final cancel = CancellationToken();
    _quickBarInsertion = cancel;
    final initialPane = ref.read(workspaceProvider).activeTab?.layout.focusedLeaf;
    final paneId = initialPane?.pane;
    final sessionId = initialPane?.session;
    final focus = paneId == null ? null : _paneFocus[paneId];
    setState(() => _quickBarSending.add(id));
    try {
      final result = await ref.read(snippetsProvider.notifier).send(id, cancel: cancel);
      if (!mounted || result == InsertResult.sent || result == InsertResult.cancelled) return;
      final l = AppLocalizations.of(context);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(result == InsertResult.unavailable ? l.snippetUnavailable : l.quickBarSendFailed)),
      );
    } on FormatException {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).quickBarInvalidSequence)));
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).quickBarSendFailed)));
      }
    } finally {
      if (identical(_quickBarInsertion, cancel)) _quickBarInsertion = null;
      if (mounted) {
        setState(() => _quickBarSending.remove(id));
        final currentPane = ref.read(workspaceProvider).activeTab?.layout.focusedLeaf;
        if (currentPane?.pane == paneId && currentPane?.session == sessionId && (focus?.canRequestFocus ?? false)) {
          focus!.requestFocus();
        }
      }
    }
  }

  void _splitAt(WorkspaceTab tab, Leaf leaf, SplitAxis axis) => _workspace.splitPane(
    tab.id,
    leaf.pane,
    axis == SplitAxis.horizontal ? PaneSide.right : PaneSide.bottom,
    expectedLayout: tab.layout,
  );

  Future<void> _rename(WorkspaceTab tab, String current) async {
    final title = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(title: AppLocalizations.of(context).rename, initial: current),
    );
    if (title != null) _workspace.rename(tab.id, title);
  }

  Future<void> _tabMenu(WorkspaceTab tab, String name, Offset p) async {
    final l = AppLocalizations.of(context);
    final state = ref.read(workspaceProvider);
    AppMenuItem<VoidCallback> closing(TabCloseScope scope, String label, IconData icon) => AppMenuItem(
      value: () => _workspace.closeTabs(tab.id, scope),
      label: label,
      icon: icon,
      enabled: state.tabsToClose(tab.id, scope).isNotEmpty,
    );
    final run = await showAppMenu<VoidCallback>(
      context: context,
      anchor: anchorAt(p),
      items: [
        AppMenuItem(value: () => _rename(tab, name), label: l.rename, icon: AppIcons.edit_outlined),
        AppMenuItem(value: () => _workspace.duplicate(tab.id), label: l.duplicate, icon: AppIcons.copy_all_outlined),
        const AppMenuDivider(),
        AppMenuItem(value: () => _workspace.closeTab(tab.id), label: l.close, icon: AppIcons.close),
        closing(TabCloseScope.left, l.closeTabsLeft, AppIcons.keyboard_double_arrow_left),
        closing(TabCloseScope.right, l.closeTabsRight, AppIcons.keyboard_double_arrow_right),
        closing(TabCloseScope.others, l.closeOtherTabs, AppIcons.tab_unselected),
      ],
    );
    run?.call();
  }

  /// A local shell gets the dropped paths typed in, quoted for it; an SSH shell offers to upload the files to its
  /// current directory instead, since a local path means nothing there (docs/UI.md §4).
  Future<void> _dropOnTerminal(TerminalSession session, List<String> paths, Offset at) async {
    final l = AppLocalizations.of(context);
    void toast(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    if (session.localShell case final shell?) {
      await session.insert(
        paths.map(shell.quote).join(' '),
        confirmMultiline: ref.read(settingsProvider).get(SettingKeys.confirmPaste),
        confirm: (preview) => confirmTerminalInsert(context, preview),
      );
      return;
    }
    final host = session.sshHost;
    if (host == null) return;
    final dir = await session.readSshWorkingDirectory(CancellationToken());
    if (!mounted) return;
    if (dir == null) return toast(l.terminalDirectoryUnknown);
    final upload = await showAppMenu<bool>(
      context: context,
      anchor: anchorAt(at),
      items: [AppMenuItem(value: true, label: l.uploadTo(dir), icon: AppIcons.upload_outlined)],
    );
    if (upload != true || !mounted) return;
    try {
      ref.read(transfersProvider.notifier).enqueue(from: null, paths: paths, to: host, targetDir: dir);
    } on OpFailure catch (e) {
      toast(fileError(l, e));
    }
  }

  /// A mouse wheel only reports vertical deltas, so the strip would scroll sideways for trackpads alone.
  void _wheelTabs(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dx != 0 || !_tabScroll.hasClients) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final position = _tabScroll.position;
      _tabScroll.jumpTo((position.pixels + event.scrollDelta.dy).clamp(0.0, position.maxScrollExtent));
    });
  }

  // Drag feedback holds labels and IDs only; it must not retain live terminal models.
  Widget _tabs(WorkspaceState state) => Listener(
    onPointerSignal: _wheelTabs,
    child: SingleChildScrollView(
      controller: _tabScroll,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Row(
        children: [
          for (final tab in state.tabs)
            // Keyed here so a new tab grows in once and closing another does not replay it.
            Reveal(
              key: ValueKey(tab.id),
              open: true,
              appear: true,
              axis: Axis.horizontal,
              child: _tabDropTarget(
                tab,
                _draggable(
                  tab,
                  null,
                  PrivacyScope.mask(
                    context,
                    tab.title ?? _workspace.session(tab.layout.focusedLeaf.session)?.title ?? '',
                  ),
                  _Tab(
                    key: ValueKey(tab.id),
                    tab: tab,
                    selected: state.active == tab.id,
                    onTap: () => _workspace.activate(tab.id),
                    onRename: (name) => _rename(tab, name),
                    onSecondaryTap: (name, p) => _tabMenu(tab, name, p),
                    onClose: () => _workspace.closeTab(tab.id),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );

  void _setNavigation({bool? expanded, double? width}) {
    setState(() {
      _navigationExpanded = expanded ?? _navigationExpanded;
      _navigationWidth = width ?? _navigationWidth;
    });
    final settings = ref.read(settingsProvider.notifier);
    if (expanded != null) settings.set(SettingKeys.navigationExpanded, expanded);
    if (width != null) settings.set(SettingKeys.navigationWidth, width);
  }

  void _setMonitorWidth(double width) {
    setState(() => _monitorWidth = width);
    ref.read(settingsProvider.notifier).set(SettingKeys.monitorWidth, width);
  }

  void _toggleAgent() => setState(() => _agentOpen = !_agentOpen);

  void _togglePrivacyMode() {
    final current = ref.read(settingsProvider).privacyMode;
    ref.read(settingsProvider.notifier).set(SettingKeys.privacyMode, !current);
  }

  /// Open or closed for every tab, and for the next start, like the monitor.
  void _setSideFiles(bool open) => ref.read(settingsProvider.notifier).set(SettingKeys.showFiles, open);

  List<Widget> _fileToolbar(FilesDock dock) {
    final l = AppLocalizations.of(context);
    return [
      AppMenuButton<FilesDock>(
        tooltip: l.dockPosition,
        icon: Icon(AppIcons.space_dashboard_outlined, size: 16),
        minWidth: 0,
        items: () => [
          for (final (side, shape, label) in [
            (FilesDock.left, DockSide.left, l.dockLeft),
            (FilesDock.right, DockSide.right, l.dockRight),
            (FilesDock.bottom, DockSide.bottom, l.dockBottom),
          ])
            AppMenuItem(value: side, label: label, glyph: DockSideIcon(shape), checked: side == dock),
        ],
        onSelected: (v) => ref.read(settingsProvider.notifier).set(SettingKeys.filesDock, v),
      ),
      IconButton(tooltip: l.closePane, onPressed: () => _setSideFiles(false), icon: Icon(AppIcons.close, size: 16)),
    ];
  }

  void _refocus(TabId tabId, PaneId pane) {
    final focused = ref.read(workspaceProvider).tabs.where((t) => t.id == tabId).firstOrNull?.layout.focused;
    if (focused == null || focused == pane) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _paneFocus[focused]?.requestFocus());
  }

  @override
  void dispose() {
    _quickBarInsertion?.cancel();
    FocusManager.instance.removeEarlyKeyEventHandler(_dragKeyHandler);
    _tabHover?.cancel();
    _tabScroll.dispose();
    if (identical(_insertUi.confirm, _confirmInsert)) _insertUi.confirm = null;
    for (final node in _paneFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (isCompactWorkspace(context)) {
      return const MobileWorkspace();
    }
    final settings = ref.watch(settingsProvider);
    final l = AppLocalizations.of(context);
    final state = ref.watch(workspaceProvider);
    final sessions = ref.watch(terminalSessionsProvider);
    final scheme = Theme.of(context).colorScheme;
    final live = {for (final t in state.tabs) ...t.layout.leaves.map((l) => l.pane)};
    _paneKeys.removeWhere((pane, _) => !live.contains(pane));
    _layoutKeys.removeWhere((id, _) => !state.tabs.any((tab) => tab.id == id));
    _paneFocus.removeWhere((pane, node) {
      if (live.contains(pane)) return false;
      node.dispose();
      return true;
    });
    final vault = state.active == null && !state.files;
    _filesBuilt |= state.files;
    // A minimized window can report 0×0 or Win32's iconic ~160×28 bar; keeping the last real width stops panels
    // from leaving, resetting their state, and sliding in again on restore.
    final size = MediaQuery.sizeOf(context);
    _windowWidth = WorkspacePage.effectiveWindowWidth(_windowWidth, size);
    final wide = _windowWidth >= WorkspaceSize.wideBreakpoint;
    final showMonitor = settings.get(SettingKeys.showMonitor);
    final monitorShown = wide ? showMonitor : _monitorOverlay;
    final showFiles = settings.get(SettingKeys.showFiles);
    final dock = settings.get(SettingKeys.filesDock);
    final settingsNotifier = ref.read(settingsProvider.notifier);
    ref.listen(settingsProvider, (before, now) {
      final (expanded, width) = (now.get(SettingKeys.navigationExpanded), now.get(SettingKeys.navigationWidth));
      if (before?.get(SettingKeys.navigationExpanded) != expanded ||
          before?.get(SettingKeys.navigationWidth) != width) {
        setState(() {
          _navigationExpanded = expanded;
          _navigationWidth = width;
        });
      }
      final monitorWidth = now.get(SettingKeys.monitorWidth);
      if (before?.get(SettingKeys.monitorWidth) != monitorWidth) setState(() => _monitorWidth = monitorWidth);
    });
    final navigationExpanded = _navigationExpanded, navigationWidth = _navigationWidth;

    Widget leaf(WorkspaceTab tab, Leaf leaf) {
      final session = sessions[leaf.session];
      if (session == null) return const SizedBox.shrink();
      final focused = tab.layout.focused == leaf.pane;
      final split = tab.layout.leaves.length > 1;
      return KeyedSubtree(
        key: _paneKeys.putIfAbsent(leaf.pane, GlobalKey.new),
        // The layout decides which pane has focus. A click moves it there first; focus that lands elsewhere by
        // itself, such as a closing dialog handing it back to the pane it came from, is sent back.
        child: Listener(
          onPointerDown: (_) => _workspace.focusPane(tab.id, leaf.pane),
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onFocusChange: (f) {
              if (f) _refocus(tab.id, leaf.pane);
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (split)
                  _draggable(
                    tab,
                    leaf.pane,
                    PrivacyScope.mask(context, session.title),
                    _PaneHeader(
                      key: ValueKey('pane-drag-${leaf.pane.value}'),
                      session: session,
                      focused: focused,
                      onTap: () => _workspace.focusPane(tab.id, leaf.pane),
                      onClose: () => _workspace.closePane(tab.id, leaf.pane),
                    ),
                  ),
                Expanded(
                  child: ColoredBox(
                    color: scheme.surfaceContainerLowest,
                    child: _PaneDropTarget(
                      key: ValueKey('pane-drop-${leaf.pane.value}'),
                      drag: _drag,
                      enabled: (drag, side) => state.active == tab.id && _canDropPane(drag, tab, leaf, side),
                      fits: (drag, side) => _dropFits(drag, tab, leaf, side),
                      onDrop: (drag, side) => _dropPane(drag, tab, leaf, side),
                      child: FileDropZone(
                        enabled: session.isLocal || session.sshHost != null,
                        preview: true,
                        onDrop: (paths, at) => unawaited(_dropOnTerminal(session, paths, at)),
                        child: TerminalPane(
                          session,
                          active: state.active == tab.id && focused,
                          visible: state.active == tab.id,
                          onKeyEvent: _onKey,
                          onAddSnippet: createSnippetFromSelection,
                          onQuickBarKeyEvent: _onQuickBarKey,
                          onAskAgent: (instruction) {
                            final draft = ref.read(agentComposerProvider);
                            final composer = ref.read(agentComposerProvider.notifier);
                            composer.setGoal(draft.goal.isEmpty ? instruction : '${draft.goal}\n$instruction');
                            setState(() => _agentOpen = true);
                          },
                          onAttachToAgent: (name, text) {
                            if (ref.read(agentComposerProvider.notifier).attachText(name, text)) {
                              setState(() => _agentOpen = true);
                            }
                          },
                          focusNode: _paneFocus.putIfAbsent(leaf.pane, FocusNode.new),
                          actions: [
                            PaneAction(
                              l.splitRight,
                              AppIcons.vertical_split_outlined,
                              () => _splitAt(tab, leaf, SplitAxis.horizontal),
                            ),
                            PaneAction(
                              l.splitDown,
                              AppIcons.horizontal_split_outlined,
                              () => _splitAt(tab, leaf, SplitAxis.vertical),
                            ),
                            PaneAction(l.duplicate, AppIcons.copy_all_outlined, () => _workspace.duplicate(tab.id)),
                            PaneAction(l.closePane, AppIcons.close, () => _workspace.closePane(tab.id, leaf.pane)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget tabBody(WorkspaceTab tab) {
      final session = sessions[tab.layout.focusedLeaf.session];
      final host = session?.sshHost;
      // A local terminal on Windows has no POSIX tools to sample; it shows no panel instead of a permanent error.
      final monitored = host != null || (session?.isLocal == true && LocalMonitorExec.supported);
      final quickBarConfig = settings.get(SettingKeys.quickBar);
      final snippetById = {for (final snippet in ref.watch(snippetsProvider)) snippet.id: snippet};
      QuickBarEntry quickBarEntry(Snippet snippet) {
        final targetWritable = session?.canInsert == true && session?.zmodemTransfer?.running != true;
        var valid = true;
        String? hint;
        if (snippet.isKeys) {
          try {
            decodeKeySequence(snippet.text);
          } on FormatException {
            valid = false;
            hint = l.quickBarInvalidSequence;
          }
        }
        if (!targetWritable && hint == null) hint = l.snippetUnavailable;
        final shortcut = quickBarConfig.shortcuts[snippet.id];
        return (
          id: snippet.id,
          label: snippet.label,
          shortcut: shortcut == null ? null : ShortcutBinding.parse(shortcut)?.label(),
          hint: hint,
          enabled: valid && targetWritable && !_quickBarSending.contains(snippet.id),
        );
      }

      final showQuickBar = isDesktopPlatform && state.active == tab.id && quickBarConfig.visible;
      return SidebarFrame(
        width: _monitorWidth,
        onResize: _setMonitorWidth,
        resizeLabel: l.resizeMonitor,
        onClose: () =>
            wide ? settingsNotifier.set(SettingKeys.showMonitor, false) : setState(() => _monitorOverlay = false),
        closeLabel: l.closePane,
        sidebar: monitored && monitorShown
            ? host != null
                  ? MonitorPanel(key: ValueKey('monitor-${tab.id.value}'), host: host, active: state.active == tab.id)
                  : MonitorPanel.local(
                      key: ValueKey('monitor-${tab.id.value}'),
                      local: const LocalMonitorExec(),
                      active: state.active == tab.id,
                    )
            : null,
        // Rebuilt as the session changes: the panel dials, so it waits for the terminal's connection and joins it.
        // A restored, refused or dropped session shows no panel instead of dialing again.
        child: ListenableBuilder(
          listenable: Listenable.merge([?session]),
          child: LayoutView(
            key: _layoutKeys.putIfAbsent(tab.id, GlobalKey.new),
            root: tab.layout.root,
            leaf: (l) => leaf(tab, l),
            onResize: (path, ratios) => _workspace.resize(tab.id, path, ratios),
          ),
          builder: (context, panes) => DockPanel(
            open: showFiles && session?.status == SessionStatus.connected,
            side: switch (dock) {
              FilesDock.left => DockSide.left,
              FilesDock.right => DockSide.right,
              FilesDock.bottom => DockSide.bottom,
            },
            onClose: () => _setSideFiles(false),
            closeLabel: l.closePane,
            resizeLabel: l.resizeToolPanel,
            showHeader: false,
            panel: session != null
                ? SideFilesPanel(
                    host: host,
                    active: state.active == tab.id,
                    tree: dock == FilesDock.bottom,
                    directory: session.directory,
                    listing: session.listingTicks,
                    toolbarActions: _fileToolbar(dock),
                  )
                : const SizedBox.shrink(),
            // The bar sends to the terminal, so it stays under the panes rather than under the files or monitor.
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: panes!),
                if (showQuickBar)
                  QuickBarStrip(
                    // A pin whose snippet was deleted elsewhere (for example by sync) is simply not shown.
                    items: [
                      for (final id in quickBarConfig.pinned)
                        if (snippetById[id] case final snippet?) quickBarEntry(snippet),
                    ],
                    onSend: (id) => unawaited(_sendQuickBar(id)),
                    onManage: _openSnippets,
                    emptyLabel: l.quickBarEmpty,
                    manageLabel: l.quickBarManage,
                  ),
              ],
            ),
          ),
        ),
      );
    }

    final activeTab = state.activeTab;
    final activeSession = activeTab == null ? null : sessions[activeTab.layout.focusedLeaf.session];
    final activeHost = activeSession?.sshHost;
    final activeMonitored = activeHost != null || (activeSession?.isLocal == true && LocalMonitorExec.supported);
    // On macOS the bar spans the window and [leading] leaves the native traffic lights room at its start.
    Widget titleBar(double leading) => Container(
      height: WorkspaceSize.titleBar,
      padding: EdgeInsets.fromLTRB(leading > 0 ? 0 : Space.xs, 0, 0, 0),
      color: scheme.surfaceContainerLow,
      child: Row(
        children: [
          if (leading > 0)
            SizedBox(
              width: leading,
              child: const DesktopDragRegion(child: SizedBox.expand()),
            ),
          Expanded(
            // The drag region sits behind the tabs rather than around them: wrapped, every click would wait out
            // its double-click timer before reaching a tab or button.
            child: Stack(
              fit: StackFit.expand,
              children: [
                const Positioned.fill(child: DesktopDragRegion(child: SizedBox.expand())),
                _TabDropTarget(
                  key: const ValueKey('workspace-tab-strip'),
                  enabled: _dragCurrent,
                  onDrop: (drag, _) => _dropOnTabStrip(drag, null, false),
                  child: Row(
                    children: [
                      Flexible(child: _tabs(state)),
                      Builder(
                        builder: (button) => IconButton(
                          tooltip: l.newConnection,
                          onPressed: () => _quickConnect(button),
                          icon: Icon(AppIcons.add, size: 18),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // A small gap keeps neighbouring selected buttons apart, like the window controls.
          Row(
            spacing: Space.xs / 2,
            children: [
              if (activeTab != null) ...[
                if (activeMonitored)
                  _BarToggle(
                    tooltip: l.monitor,
                    icon: AppIcons.monitor_heart_outlined,
                    selected: monitorShown,
                    onPressed: () => wide
                        ? settingsNotifier.set(SettingKeys.showMonitor, !showMonitor)
                        : setState(() => _monitorOverlay = !_monitorOverlay),
                  ),
                if (activeSession != null)
                  _BarToggle(
                    tooltip: l.files,
                    icon: AppIcons.folder_outlined,
                    selected: showFiles,
                    onPressed: () => _setSideFiles(!showFiles),
                  ),
                AppMenuButton<SplitAxis>(
                  tooltip: l.split,
                  icon: Icon(AppIcons.vertical_split_outlined, size: 18),
                  onSelected: _workspace.split,
                  items: () => [
                    AppMenuItem(
                      value: SplitAxis.horizontal,
                      label: l.splitRight,
                      icon: AppIcons.vertical_split_outlined,
                    ),
                    AppMenuItem(
                      value: SplitAxis.vertical,
                      label: l.splitDown,
                      icon: AppIcons.horizontal_split_outlined,
                    ),
                  ],
                ),
              ],
              _BarToggle(
                key: const ValueKey('privacy-mode-toggle'),
                tooltip: settings.privacyMode ? l.privacyModeDisable : l.privacyModeEnable,
                icon: settings.privacyMode ? AppIcons.visibility_off_outlined : AppIcons.visibility_outlined,
                selected: settings.privacyMode,
                onPressed: _togglePrivacyMode,
              ),
              const TransfersButton(),
              const UpdateAvailableButton(),
            ],
          ),
          const SizedBox(width: Space.xs),
          WindowControls(
            minimizeLabel: l.windowMinimize,
            maximizeLabel: l.windowMaximize,
            restoreLabel: l.windowRestore,
            closeLabel: l.windowClose,
          ),
        ],
      ),
    );

    // A page of another kind fades in over the one it replaces; terminal tabs switch at once, as a browser's do.
    final kind = vault
        ? 0
        : state.files
        ? 1
        : 2;
    final animatePages = _pageKind != null && kind != _pageKind;
    _pageKind = kind;
    const backdrop = BackgroundImageView(slot: BackgroundSlot.app);
    final pages = <(bool, Widget)>[
      (
        vault,
        PageVisibility(
          key: const ValueKey('vault'),
          visible: vault,
          animate: animatePages,
          backdrop: backdrop,
          child: VaultPage(
            active: vault,
            onConnect: _workspace.openHost,
            locals: [
              for (final local in ref.watch(localProfilesProvider))
                VaultLocal(
                  id: local.id,
                  title: local.label,
                  subtitle:
                      local.portable != null && LocalProfiles.resolve(local, ref.watch(localShellsProvider)) == null
                      ? l.syncLocalTerminalUnavailable
                      : local.directory.isEmpty
                      ? local.shell?.name ?? local.portable?.kind.name ?? ''
                      : local.directory,
                  matches: local.matches,
                  onOpen: () {
                    final target = ref.read(localProfilesProvider.notifier).resolveForLaunch(local);
                    if (target == null) {
                      showSideDrawer<void>(context, (_) => LocalProfileForm(profile: local));
                    } else {
                      _workspace.openLocal(target.shell, directory: target.directory, label: local.label);
                    }
                  },
                  editor: (_) => LocalProfileForm(profile: local),
                  onDelete: () => ref.read(localProfilesProvider.notifier).delete(local.id),
                ),
            ],
            localForm: isDesktopPlatform ? (_) => const LocalProfileForm() : null,
          ),
        ),
      ),
      if (_filesBuilt)
        (
          state.files,
          PageVisibility(
            key: const ValueKey('files'),
            visible: state.files,
            animate: animatePages,
            backdrop: backdrop,
            child: FilesPage(active: state.files),
          ),
        ),
      for (final tab in state.tabs)
        (
          state.active == tab.id && !state.files,
          PageVisibility(
            key: ValueKey(tab.id),
            visible: state.active == tab.id && !state.files,
            animate: animatePages,
            backdrop: backdrop,
            child: tabBody(tab),
          ),
        ),
    ];

    return SidePanelAnchor(
      navigationWidth: navigationExpanded ? navigationWidth : WorkspaceSize.rail,
      child: Scaffold(
        key: _surfaceKey,
        body: Focus(
          onKeyEvent: _onKey,
          child: WindowLeadingInset(
            builder: (context, leading) {
              final frame = NavigationFrame(
                expanded: navigationExpanded,
                width: navigationWidth,
                resizeLabel: l.resizeNavigation,
                onResize: (width) => _setNavigation(width: width),
                onExpandedChanged: (expanded) => _setNavigation(expanded: expanded),
                navigation: _buildNavigation(
                  context,
                  l: l,
                  navigationExpanded: navigationExpanded,
                  navigationWidth: navigationWidth,
                  vault: vault,
                  files: state.files,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (leading == 0) ...[titleBar(0), const Divider(height: WorkspaceSize.divider)],
                    Expanded(
                      key: const ValueKey('workspace-content'),
                      // Not IndexedStack: its wrappers are unkeyed, so closing a middle tab would rebuild the panes
                      // after it.
                      child: DockPanel(
                        open: _agentOpen,
                        onClose: () => setState(() => _agentOpen = false),
                        closeLabel: l.close,
                        resizeLabel: l.aiAgentTitle,
                        showHeader: false,
                        panel: _agentOpen
                            ? AgentPanel(onClose: () => setState(() => _agentOpen = false))
                            : const SizedBox.shrink(),
                        child: Stack(
                          fit: StackFit.expand,
                          // The page showing is painted last, so the one it replaces stays underneath while it fades in.
                          children: [
                            const BackgroundImageView(slot: BackgroundSlot.app),
                            for (final (shown, page) in pages)
                              if (!shown) page,
                            for (final (shown, page) in pages)
                              if (shown) page,
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              );
              // Keyed, so the page keeps its state when the bar moves above it.
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (leading > 0) ...[titleBar(leading), const Divider(height: WorkspaceSize.divider)],
                  Expanded(key: const ValueKey('workspace-frame'), child: frame),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildNavigation(
    BuildContext context, {
    required AppLocalizations l,
    required bool navigationExpanded,
    required double navigationWidth,
    required bool vault,
    required bool files,
  }) {
    Widget rail({required bool linkConnected}) {
      final scheme = Theme.of(context).colorScheme;
      return IconRail(
        header: const DesktopDragRegion(child: Center(child: BrandMark())),
        expandedHeader: DesktopDragRegion(
          child: Center(child: BrandLogo(width: min(BrandLogo.maxWidth, navigationWidth - Space.lg * 2))),
        ),
        expanded: navigationExpanded,
        width: navigationWidth,
        toggleLabel: navigationExpanded ? l.navigationCollapse : l.navigationExpand,
        onToggle: () => _setNavigation(expanded: !navigationExpanded),
        groups: [
          [
            RailItem(icon: AppIcons.dns_outlined, label: l.hosts, selected: vault, onTap: _workspace.showVault),
            RailItem(icon: AppIcons.folder_copy_outlined, label: l.sftp, selected: files, onTap: _workspace.showFiles),
          ],
          [
            RailItem(
              icon: AppIcons.auto_awesome_outlined,
              label: l.aiAgentRail,
              selected: _agentOpen,
              onTap: _toggleAgent,
            ),
            RailItem(icon: AppIcons.key_outlined, label: l.keys, onTap: _openKeys),
            RailItem(icon: AppIcons.lan_outlined, label: l.proxy, onTap: _openProxies),
            RailItem(icon: AppIcons.route_outlined, label: l.portForwarding, onTap: _openForwarding),
            RailItem(icon: AppIcons.code, label: l.snippets, onTap: _openSnippets),
            RailItem(icon: AppIcons.verified_user_outlined, label: l.hostKeys, onTap: _openTrust),
            RailItem(icon: AppIcons.receipt_long_outlined, label: l.logs, onTap: _openLogs),
            if (isDesktopPlatform)
              RailItem(
                icon: AppIcons.phonelink_outlined,
                label: l.linkTitle,
                tooltip: linkConnected ? '${l.linkTitle} · ${l.linkOnline}' : null,
                statusColor: linkConnected ? scheme.primary : null,
                statusKey: const ValueKey('rail-link-connected'),
                onTap: _openLink,
              ),
          ],
        ],
        bottom: [
          RailItem(icon: AppIcons.search, label: l.commandPalette, onTap: _openPalette),
          RailItem(icon: AppIcons.settings_outlined, label: l.settings, onTap: _openSettings),
        ],
      );
    }

    if (!isDesktopPlatform) return rail(linkConnected: false);
    final linkHost = ref.watch(linkHostControllerProvider);
    final linkClient = ref.watch(linkClientControllerProvider);
    return ListenableBuilder(
      listenable: Listenable.merge([linkHost, linkClient]),
      builder: (context, _) => rail(linkConnected: linkHost.connectedCount > 0 || linkClient.connected),
    );
  }
}

/// A title-bar button for something that stays on or off, such as a panel.
class _BarToggle extends StatelessWidget {
  const _BarToggle({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.selected,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      toggled: selected,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: selected ? 1 : 0),
        duration: Motion.of(context, Motion.normal),
        curve: Motion.move,
        builder: (context, t, _) => IconButton(
          tooltip: tooltip,
          onPressed: onPressed,
          style: t == 0
              ? null
              : IconButton.styleFrom(
                  backgroundColor: scheme.primary.withValues(alpha: .12 * t),
                  foregroundColor: Color.lerp(scheme.onSurfaceVariant, scheme.primary, t),
                ),
          icon: Icon(icon, size: 18),
        ),
      ),
    );
  }
}

class SessionStatusIcon extends StatelessWidget {
  const SessionStatusIcon(this.status, {super.key, this.unread = false});

  final SessionStatus status;

  /// New output in a tab nobody is looking at: the dot gets a ring.
  final bool unread;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return switch (status) {
      SessionStatus.connecting => const SizedBox.square(
        dimension: 11,
        child: CircularProgressIndicator(strokeWidth: 1.5),
      ),
      SessionStatus.connected when unread => Container(
        width: 11,
        height: 11,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: scheme.primary, width: 2),
        ),
        alignment: Alignment.center,
        child: Icon(AppIcons.circle, size: 4, color: scheme.primary),
      ),
      SessionStatus.connected => Icon(AppIcons.circle, size: 8, color: scheme.primary),
      SessionStatus.idle => Icon(AppIcons.circle_outlined, size: 8, color: scheme.onSurfaceVariant),
      SessionStatus.failed || SessionStatus.disconnected => Icon(AppIcons.link_off, size: 13, color: scheme.error),
    };
  }
}

/// Only shown in split tabs, where it tells panes apart; the focused one carries the accent.
class _PaneHeader extends StatelessWidget {
  const _PaneHeader({
    super.key,
    required this.session,
    required this.focused,
    required this.onTap,
    required this.onClose,
  });

  final TerminalSession session;
  final bool focused;
  final VoidCallback onTap, onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: scheme.surfaceContainerLow,
      child: InkWell(
        onTap: onTap,
        child: AnimatedContainer(
          duration: Motion.of(context, Motion.quick),
          height: WorkspaceSize.paneHeader,
          padding: const EdgeInsets.only(left: Space.sm, right: Space.xs),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: focused ? scheme.primary : scheme.outlineVariant, width: focused ? 2 : 1),
            ),
          ),
          child: ListenableBuilder(
            listenable: session,
            builder: (context, _) {
              final rawNote = session.sshHost?.label ?? session.localLabel ?? '';
              final note = PrivacyScope.mask(context, rawNote);
              final targetLabel = PrivacyScope.mask(context, session.targetLabel);
              return Row(
                children: [
                  SizedBox.square(dimension: 14, child: Center(child: SessionStatusIcon(session.status))),
                  const SizedBox(width: Space.sm),
                  // Expanded keeps the close button at the pane edge even when the title is short.
                  Expanded(
                    child: Tooltip(
                      message: note.isNotEmpty ? '$note  $targetLabel' : targetLabel,
                      child: Row(
                        children: [
                          if (rawNote.isNotEmpty) ...[
                            Flexible(
                              child: PrivacyText(
                                rawNote,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: focused ? scheme.onSurface : scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                          ],
                          Expanded(
                            child: PrivacyText(
                              session.targetLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: session.isLocal && rawNote.isEmpty
                                    ? (focused ? scheme.onSurface : scheme.onSurfaceVariant)
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: AppLocalizations.of(context).closePane,
                    onPressed: onClose,
                    constraints: const BoxConstraints.tightFor(width: 22, height: 22),
                    style: IconButton.styleFrom(minimumSize: const Size(22, 22), padding: EdgeInsets.zero),
                    icon: Icon(AppIcons.close, size: 13),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _Tab extends ConsumerStatefulWidget {
  const _Tab({
    super.key,
    required this.tab,
    required this.selected,
    required this.onTap,
    required this.onRename,
    required this.onSecondaryTap,
    required this.onClose,
  });

  final WorkspaceTab tab;
  final bool selected;
  final VoidCallback onTap, onClose;
  final void Function(String name) onRename;
  final void Function(String name, Offset globalPosition) onSecondaryTap;

  @override
  ConsumerState<_Tab> createState() => _TabState();
}

class _TabState extends ConsumerState<_Tab> {
  final _clicks = DoubleClick();
  List<TerminalSession> _sessions = [];
  var _hovered = false;

  void _listen(List<TerminalSession> sessions) {
    if (listEquals(_sessions, sessions)) return;
    for (final session in _sessions) {
      session.removeListener(_changed);
    }
    _sessions = sessions;
    for (final session in _sessions) {
      session.addListener(_changed);
    }
  }

  void _changed() => setState(() {});

  TerminalSession? get _focused =>
      _sessions.where((session) => session.id == widget.tab.layout.focusedLeaf.session).firstOrNull;

  String get _name => widget.tab.title ?? _focused?.title ?? '';

  void _tap() {
    widget.onTap();
    if (_clicks.hit) widget.onRename(_name);
  }

  void _secondaryTap(TapUpDetails details) => widget.onSecondaryTap(_name, details.globalPosition);

  @override
  void dispose() {
    _listen(const []);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sessions = ref.watch(terminalSessionsProvider);
    _listen([for (final leaf in widget.tab.layout.leaves) ?sessions[leaf.session]]);
    if (_focused == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final selected = widget.selected;
    final count = widget.tab.layout.leaves.length;
    final tokens = StyleTokens.of(context);
    final raised = selected && tokens.layered;
    final tabRadius = tokens.glass ? Radii.pill : Radii.control;
    Widget raise(Widget child) => raised ? RaisedSurface(radius: tabRadius, lift: .22, child: child) : child;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: Space.xs),
      child: Center(
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: raise(
            AnimatedContainer(
              duration: Motion.of(context, Motion.quick),
              decoration: raised
                  ? const BoxDecoration()
                  : BoxDecoration(
                      color: selected
                          ? scheme.surface
                          : _hovered
                          ? scheme.onSurface.withValues(alpha: .05)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(Radii.control),
                      border: Border.all(color: selected ? scheme.outlineVariant : Colors.transparent),
                      boxShadow: selected
                          ? [
                              BoxShadow(
                                color: scheme.shadow.withValues(alpha: .06),
                                blurRadius: 4,
                                offset: const Offset(0, 1),
                              ),
                            ]
                          : null,
                    ),
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  borderRadius: BorderRadius.circular(Radii.control),
                  onTap: _tap,
                  onSecondaryTapUp: _secondaryTap,
                  // Sized to the title within the limits; a short title leaves its room before the close button, which
                  // keeps to the right edge.
                  child: IntrinsicWidth(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: WorkspaceSize.tabMin, maxWidth: WorkspaceSize.tabMax),
                      child: SizedBox(
                        height: WorkspaceSize.tabHeight,
                        child: Padding(
                          padding: const EdgeInsets.only(left: Space.sm, right: Space.xs),
                          child: Row(
                            children: [
                              SizedBox.square(
                                dimension: 14,
                                child: Center(
                                  child: SessionStatusIcon(_focused!.status, unread: _sessions.any((s) => s.unread)),
                                ),
                              ),
                              const SizedBox(width: Space.sm),
                              Expanded(
                                child: PrivacyText(
                                  count > 1 ? '$_name · $count' : _name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: selected ? scheme.onSurface : scheme.onSurfaceVariant),
                                ),
                              ),
                              const SizedBox(width: Space.xs),
                              // The close button shows on the current tab and on hover, so idle tabs read cleanly.
                              AnimatedOpacity(
                                opacity: selected || _hovered ? 1 : 0,
                                duration: Motion.of(context, Motion.quick),
                                child: IconButton(
                                  tooltip: AppLocalizations.of(context).close,
                                  onPressed: widget.onClose,
                                  constraints: const BoxConstraints.tightFor(width: 20, height: 20),
                                  style: IconButton.styleFrom(
                                    minimumSize: const Size(20, 20),
                                    padding: EdgeInsets.zero,
                                  ),
                                  icon: Icon(AppIcons.close, size: 13),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
