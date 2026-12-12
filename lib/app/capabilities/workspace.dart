import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../foundation/ids.dart';
import '../../foundation/result.dart';
import '../../features/ai/api.dart' show localAgentHostId;
import '../../features/capabilities/api.dart';
import '../../features/hosts/api.dart';
import '../../features/terminal/api.dart';
import '../../features/workspace/api.dart';
import '../../design/interface_style.dart';

List<Capability> workspaceCapabilities(Ref ref) {
  Workspace workspace() => ref.read(workspaceProvider.notifier);

  return [
    FunctionCapability(
      'session.open',
      Effect.connect,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'hostId': {'type': 'string'},
          'shell': {
            'type': 'string',
            'enum': ['posix', 'powershell', 'pwsh', 'cmd'],
          },
        },
        'required': ['hostId'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, context) async {
        final rawHost = a.require<String>('hostId');
        if (HostId(rawHost) == localAgentHostId) {
          final shells = ref.read(localShellsProvider);
          final requested = a.optional<String>('shell');
          LocalShell? picked;
          if (requested != null) {
            picked = shells.where((s) => _matchesLocalShell(s.kind, requested)).firstOrNull;
            if (picked == null) return const Err(AppError('notFound', detail: 'localShell'));
          } else {
            const preferred = [
              LocalShellKind.pwsh,
              LocalShellKind.powershell,
              LocalShellKind.cmd,
              LocalShellKind.zsh,
              LocalShellKind.bash,
              LocalShellKind.sh,
            ];
            for (final kind in preferred) {
              picked = shells.where((s) => s.kind == kind).firstOrNull;
              if (picked != null) break;
            }
            picked ??= shells.firstOrNull;
          }
          if (picked == null) return const Err(AppError('notFound', detail: 'localShell'));
          final tab = workspace().openLocal(picked);
          return Ok({'tabId': tab.value, ...await _settledTab(ref, tab, context)});
        }
        final host = ref.read(hostsProvider.notifier).byId(HostId(rawHost));
        if (host == null) return const Err(AppError('notFound', detail: 'host'));
        final tab = workspace().openHost(
          host,
          authorizeInitialConnection: context.origin == Origin.externalAgent ? () => context.isCurrent : null,
        );
        return Ok({'tabId': tab.value, ...await _settledTab(ref, tab, context)});
      },
    ),
    FunctionCapability(
      'session.openLocal',
      Effect.connect,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'executable': {'type': 'string'},
        },
        'required': ['executable'],
      },
      (a, _) async {
        final executable = a.require<String>('executable');
        final shell = ref.read(localShellsProvider).where((s) => s.executable == executable).firstOrNull;
        if (shell == null) return const Err(AppError('notFound', detail: 'localShell'));
        return Ok({'tabId': workspace().openLocal(shell).value});
      },
    ),
    FunctionCapability(
      'session.close',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string'},
          'paneId': {'type': 'string'},
        },
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, _) async {
        final id = a.optional<String>('tabId'), pane = a.optional<String>('paneId');
        if (pane != null) {
          final tab = id == null ? ref.read(workspaceProvider).activeTab : _tab(ref, TabId(id));
          if (tab == null) return const Err(AppError('notFound', detail: 'tab'));
          final leaf = _leaf(tab, pane);
          if (leaf == null) return const Err(AppError('notFound', detail: 'pane'));
          workspace().closePane(tab.id, leaf.pane);
        } else if (id == null) {
          workspace().closeFocused();
        } else {
          if (_tab(ref, TabId(id)) == null) return const Err(AppError('notFound', detail: 'tab'));
          workspace().closeTab(TabId(id));
        }
        return const Ok(null);
      },
    ),
    FunctionCapability(
      'workspace.focus',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string', 'description': 'omit for the host vault or the view'},
          'paneId': {'type': 'string'},
          'view': {
            'type': 'string',
            'enum': ['vault', 'files'],
            'description': 'a page that is not a tab; ignored with tabId',
          },
        },
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, _) async {
        final id = a.optional<String>('tabId'), pane = a.optional<String>('paneId');
        if (id != null || pane != null) {
          final tab = id == null ? ref.read(workspaceProvider).activeTab : _tab(ref, TabId(id));
          if (tab == null) return const Err(AppError('notFound', detail: 'tab'));
          final leaf = _leaf(tab, pane);
          if (leaf == null) return const Err(AppError('notFound', detail: 'pane'));
          workspace().focusPane(tab.id, leaf.pane);
          workspace().activate(tab.id);
        } else if (a.optional<String>('view') == 'files') {
          workspace().showFiles();
        } else {
          workspace().showVault();
        }
        return const Ok(null);
      },
    ),
    FunctionCapability(
      'workspace.split',
      Effect.connect,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'axis': {
            'type': 'string',
            'enum': ['horizontal', 'vertical'],
          },
          'tabId': {'type': 'string'},
          'paneId': {'type': 'string'},
          'side': {
            'type': 'string',
            'enum': ['left', 'right', 'top', 'bottom'],
          },
        },
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, context) async {
        final rawAxis = a.optional<String>('axis'), rawSide = a.optional<String>('side');
        final axis = SplitAxis.values.asNameMap()[rawAxis], side = PaneSide.values.asNameMap()[rawSide];
        if ((rawAxis != null && axis == null) || (rawSide == null && axis == null)) {
          return const Err(AppError('invalidArgument', detail: 'axis'));
        }
        if (rawSide != null && side == null) return const Err(AppError('invalidArgument', detail: 'side'));
        final id = a.optional<String>('tabId');
        final tab = id == null ? ref.read(workspaceProvider).activeTab : _tab(ref, TabId(id));
        if (tab == null) return const Err(AppError('cannotSplit'));
        final leaf = _leaf(tab, a.optional<String>('paneId'));
        if (leaf == null) return const Err(AppError('notFound', detail: 'pane'));
        final added = workspace().splitPane(
          tab.id,
          leaf.pane,
          side ?? (axis == SplitAxis.horizontal ? PaneSide.right : PaneSide.bottom),
          authorizeInitialConnection: context.origin == Origin.externalAgent ? () => context.isCurrent : null,
        );
        return added == null ? const Err(AppError('cannotSplit')) : Ok({'tabId': tab.id.value, 'paneId': added.value});
      },
    ),
    FunctionCapability(
      'workspace.moveTerminal',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'sourceTabId': {'type': 'string'},
          'sourcePaneId': {'type': 'string'},
          'targetTabId': {'type': 'string'},
          'targetPaneId': {'type': 'string'},
          'side': {
            'type': 'string',
            'enum': ['left', 'right', 'top', 'bottom'],
          },
        },
        'required': ['sourceTabId', 'targetTabId', 'targetPaneId', 'side'],
      },
      (a, _) async {
        final side = PaneSide.values.asNameMap()[a.require<String>('side')];
        if (side == null) return const Err(AppError('invalidArgument', detail: 'side'));
        final source = a.optional<String>('sourcePaneId');
        final moved = workspace().moveTerminal(
          sourceTabId: TabId(a.require<String>('sourceTabId')),
          sourcePaneId: source == null ? null : PaneId(source),
          targetTabId: TabId(a.require<String>('targetTabId')),
          targetPaneId: PaneId(a.require<String>('targetPaneId')),
          side: side,
        );
        return moved ? const Ok(null) : const Err(AppError('cannotMoveTerminal'));
      },
    ),
    FunctionCapability(
      'workspace.detachPane',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string'},
          'paneId': {'type': 'string'},
          'index': {'type': 'integer', 'minimum': 0},
        },
        'required': ['tabId', 'paneId', 'index'],
      },
      (a, _) async {
        final tab = workspace().detachPane(
          TabId(a.require<String>('tabId')),
          PaneId(a.require<String>('paneId')),
          a.require<int>('index'),
        );
        return tab == null ? const Err(AppError('cannotMoveTerminal')) : Ok({'tabId': tab.value});
      },
    ),
    FunctionCapability(
      'session.reconnect',
      Effect.connect,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string', 'description': 'omit for the active tab'},
          'paneId': {'type': 'string'},
        },
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, context) async {
        final id = a.optional<String>('tabId');
        final tab = id == null ? ref.read(workspaceProvider).activeTab : _tab(ref, TabId(id));
        if (tab == null) return const Err(AppError('notFound', detail: 'tab'));
        final leaf = _leaf(tab, a.optional<String>('paneId'));
        if (leaf == null) return const Err(AppError('notFound', detail: 'pane'));
        final s = workspace().session(leaf.session);
        if (s == null) return const Err(AppError('notFound', detail: 'session'));
        if (!s.canReconnect) return const Err(AppError('cannotReconnect'));
        unawaited(s.connect(null, context.origin == Origin.externalAgent ? () => context.isCurrent : null));
        return context.origin.isAgent ? Ok(await _settled(s, context)) : const Ok(null);
      },
    ),
    FunctionCapability(
      'workspace.renameTab',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string'},
          'title': {
            'type': ['string', 'null'],
            'description': 'null or empty goes back to the host name',
          },
        },
        'required': ['tabId'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, c) async {
        final id = TabId(a.require<String>('tabId'));
        final tab = _tab(ref, id);
        if (tab == null) return const Err(AppError('notFound', detail: 'tab'));
        final before = tab.title;
        workspace().rename(id, a.optional<String>('title'));
        if (c.origin != Origin.agent) return const Ok(null);
        // Airy's own record of the change, so the user can undo it; the runtime keeps it from the model.
        return Ok({
          'undo': {
            'capability': 'workspace.restoreTabTitle',
            'args': {'tabId': id.value, 'before': before, 'after': _tab(ref, id)?.title},
          },
        });
      },
    ),
    // Undoes Airy's rename for the user only while the tab still has the title Airy gave it.
    FunctionCapability('workspace.restoreTabTitle', Effect.localChange, (a, c) async {
      if (c.origin.isAgent) return const Err(AppError('notExposed'));
      final id = TabId(a.require<String>('tabId'));
      final tab = _tab(ref, id);
      if (tab == null || tab.title != a.optional<String>('after')) return Ok({'restored': 0, 'conflicts': 1});
      workspace().rename(id, a.optional<String>('before'));
      return Ok({'restored': 1, 'conflicts': 0});
    }),
    FunctionCapability(
      'workspace.duplicateTab',
      Effect.connect,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string', 'description': 'omit for the active tab'},
        },
      },
      (a, _) async {
        final id = a.optional<String>('tabId');
        final tab = id == null ? ref.read(workspaceProvider).activeTab : _tab(ref, TabId(id));
        final copy = tab == null ? null : workspace().duplicate(tab.id);
        return copy == null ? const Err(AppError('notFound', detail: 'tab')) : Ok({'tabId': copy.value});
      },
    ),
    FunctionCapability(
      'workspace.closeTabs',
      Effect.localChange,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'tabId': {'type': 'string', 'description': 'the tab that stays open'},
          'scope': {
            'type': 'string',
            'enum': ['left', 'right', 'others'],
          },
        },
        'required': ['tabId', 'scope'],
      },
      agentExposed: true,
      externalAgentExposed: true,
      (a, _) async {
        final id = TabId(a.require<String>('tabId'));
        final scope = TabCloseScope.values.asNameMap()[a.require<String>('scope')];
        if (scope == null) return const Err(AppError('invalidArgument', detail: 'scope'));
        if (_tab(ref, id) == null) return const Err(AppError('notFound', detail: 'tab'));
        return Ok({'closed': workspace().closeTabs(id, scope)});
      },
    ),
  ];
}

bool _matchesLocalShell(LocalShellKind kind, String name) => switch (name) {
  'pwsh' => kind == LocalShellKind.pwsh,
  'powershell' => kind == LocalShellKind.powershell,
  'cmd' => kind == LocalShellKind.cmd,
  'posix' =>
    kind == LocalShellKind.sh ||
        kind == LocalShellKind.bash ||
        kind == LocalShellKind.zsh ||
        kind == LocalShellKind.unix,
  _ => false,
};

Future<Map<String, Object?>> _settledTab(Ref ref, TabId id, RequestContext context) async {
  if (!context.origin.isAgent) return const {};
  final tab = _tab(ref, id);
  final session = tab == null ? null : ref.read(workspaceProvider.notifier).session(tab.layout.focusedLeaf.session);
  return session == null ? const {} : _settled(session, context);
}

/// Waits up to [limit] for [session] to connect, fail or drop, so an agent learns the real outcome rather than
/// that the request was accepted. `connecting` after the limit usually means it is waiting for the user.
Future<Map<String, Object?>> _settled(
  TerminalSession session,
  RequestContext context, {
  Duration limit = const Duration(seconds: 20),
}) async {
  bool settled() => session.status != SessionStatus.idle && session.status != SessionStatus.connecting;
  if (!settled()) {
    final done = Completer<void>();
    void check() {
      if (settled() && !done.isCompleted) done.complete();
    }

    void stop() {
      if (!done.isCompleted) done.complete();
    }

    session.addListener(check);
    final timer = Timer(limit, stop);
    context.cancellation?.whenCancelled.then((_) => stop());
    try {
      await done.future;
    } finally {
      timer.cancel();
      session.removeListener(check);
    }
  }
  return {
    'state': session.status == SessionStatus.idle ? SessionStatus.connecting.name : session.status.name,
    if (session.status == SessionStatus.failed && session.error != null) 'error': session.error!.kind.name,
  };
}

WorkspaceTab? _tab(Ref ref, TabId id) => ref.read(workspaceProvider).tabs.where((t) => t.id == id).firstOrNull;

Leaf? _leaf(WorkspaceTab tab, String? pane) =>
    pane == null ? tab.layout.focusedLeaf : tab.layout.leaves.where((leaf) => leaf.pane == PaneId(pane)).firstOrNull;

List<PaletteEntry> workspacePaletteEntries(PaletteContext c) {
  final l = c.l;
  final state = c.ref.read(workspaceProvider);
  final workspace = c.ref.read(workspaceProvider.notifier);
  return [
    for (final t in state.tabs)
      if (workspace.session(t.layout.focusedLeaf.session) case final s?)
        PaletteEntry(
          section: PaletteSection.sessions,
          title: t.title ?? s.title,
          subtitle: s.targetLabel,
          icon: AppIcons.terminal,
          run: () => c.dispatch('workspace.focus', {'tabId': t.id.value}),
        ),
    PaletteEntry(
      section: PaletteSection.actions,
      title: l.newConnection,
      icon: AppIcons.add,
      run: () => c.dispatch('workspace.focus'),
    ),
    for (final shell in c.ref.read(localShellsProvider))
      PaletteEntry(
        section: PaletteSection.actions,
        title: shell.name,
        subtitle: shell.executable,
        icon: AppIcons.terminal,
        run: () => c.dispatch('session.openLocal', {'executable': shell.executable}),
      ),
    if (state.activeTab != null) ...[
      PaletteEntry(
        section: PaletteSection.actions,
        title: l.splitRight,
        icon: AppIcons.vertical_split_outlined,
        run: () => c.dispatch('workspace.split', {'axis': 'horizontal'}),
      ),
      PaletteEntry(
        section: PaletteSection.actions,
        title: l.splitDown,
        icon: AppIcons.horizontal_split_outlined,
        run: () => c.dispatch('workspace.split', {'axis': 'vertical'}),
      ),
      PaletteEntry(
        section: PaletteSection.actions,
        title: l.closePane,
        icon: AppIcons.close,
        run: () => c.dispatch('session.close'),
      ),
      PaletteEntry(
        section: PaletteSection.actions,
        title: l.duplicate,
        icon: AppIcons.copy_all_outlined,
        run: () => c.dispatch('workspace.duplicateTab'),
      ),
      if (workspace.focusedSession?.canReconnect ?? false)
        PaletteEntry(
          section: PaletteSection.actions,
          title: l.retry,
          icon: AppIcons.refresh,
          run: () => c.dispatch('session.reconnect'),
        ),
    ],
  ];
}
