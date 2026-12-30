import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/popup.dart';
import '../../../design/privacy.dart';
import '../../../design/select.dart';
import '../../../design/style_preview.dart';
import '../../../design/theme.dart';
import '../../../design/theme_names.dart';
import '../../../foundation/app_info.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../../../platform/mobile_platform.dart';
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
import '../../sync/api.dart';
import '../../terminal/api.dart';
import '../application/workspace.dart';
import 'mobile_terminal_screen.dart';
import 'remote_airy.dart';
import 'workspace_page.dart' show SessionStatusIcon;

enum _MobileNavTab { hosts, airy, link, me }

/// Pure mobile 4-tab workspace shell (Hosts / Airy / Link / Me) with full-screen immersive terminal routes,
/// floating active-session capsule, global remote approval banner, native keep-alive, and biometric app lock
/// (docs/MOBILE.md §3).
class MobileWorkspace extends ConsumerStatefulWidget {
  const MobileWorkspace({super.key});

  @override
  ConsumerState<MobileWorkspace> createState() => _MobileWorkspaceState();
}

class _MobileWorkspaceState extends ConsumerState<MobileWorkspace> with WidgetsBindingObserver {
  _MobileNavTab _tab = _MobileNavTab.hosts;
  var _airyBuilt = false;
  var _terminalRouteOpen = false;
  (bool, int)? _lastKeepAlive;

  Workspace get _workspace => ref.read(workspaceProvider.notifier);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isMobilePlatform) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(ref.read(linkClientControllerProvider).ensureConnected());
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_lastKeepAlive?.$1 == true) {
      unawaited(MobilePlatform.stopKeepAlive());
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!isMobilePlatform) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(linkClientControllerProvider).ensureConnected());
    }
  }

  void _syncKeepAlive(BuildContext context, int activeCount, bool enabled) {
    if (!isMobilePlatform) return;
    final shouldRun = enabled && activeCount > 0;
    final next = (shouldRun, activeCount);
    if (_lastKeepAlive == next) return;
    _lastKeepAlive = next;
    if (shouldRun) {
      final l = AppLocalizations.of(context);
      unawaited(
        MobilePlatform.startKeepAlive(title: l.mobileKeepAliveTitle, subtitle: l.mobileKeepAliveSubtitle(activeCount)),
      );
    } else {
      unawaited(MobilePlatform.stopKeepAlive());
    }
  }

  void _openTerminalScreen() {
    if (_terminalRouteOpen || !mounted) return;
    _terminalRouteOpen = true;
    unawaited(
      Navigator.of(context)
          .push<void>(
            appPageRoute<void>(context, slideFrom: const Offset(0, 0.04), builder: (_) => const MobileTerminalScreen()),
          )
          .whenComplete(() => _terminalRouteOpen = false),
    );
  }

  void _openHost(Host host) {
    _workspace.openHost(host);
    _openTerminalScreen();
  }

  void _openFiles() => unawaited(
    Navigator.of(context).push<void>(
      appPageRoute<void>(
        context,
        builder: (routeContext) => MobileFilesPage(
          onAskAiry: (prompt) {
            Navigator.of(routeContext).pop();
            _askAiry(prompt);
          },
        ),
      ),
    ),
  );

  void _askAiry(String seed) {
    if (seed.trim().isNotEmpty) {
      final draft = ref.read(agentComposerProvider);
      final composer = ref.read(agentComposerProvider.notifier);
      composer.setGoal(draft.goal.isEmpty ? seed : '${draft.goal}\n$seed');
    }
    setState(() => _tab = _MobileNavTab.airy);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final palette = BrandPalette.of(context);
    final state = ref.watch(workspaceProvider);
    final sessions = ref.watch(terminalSessionsProvider);
    final linkClient = ref.watch(linkClientControllerProvider);
    if (_tab == _MobileNavTab.airy) _airyBuilt = true;
    final agentRuntime = _airyBuilt ? ref.watch(agentRuntimeProvider) : null;
    final keepAliveEnabled = ref.watch(settingsProvider.select((s) => s.get(SettingKeys.mobileKeepAlive)));

    final activeTab = state.activeTab ?? state.tabs.firstOrNull;
    final activeLeaf = activeTab?.layout.focusedLeaf;
    final activeSession = activeLeaf == null ? null : sessions[activeLeaf.session];

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final totalActive = state.tabs.length + (linkClient.connected ? 1 : 0);
      _syncKeepAlive(context, totalActive, keepAliveEnabled);
    });

    final hasAppBg = ref.watch(settingsProvider.select((s) => s.get(imageSetting(BackgroundSlot.app)) != null));

    final useRail = MediaQuery.sizeOf(context).width >= MobileSize.railBreakpoint;
    final tokens = StyleTokens.of(context);
    final canvas = tokens.canvasOr(palette.background);
    final pageBackdrop = BackgroundImageView(slot: BackgroundSlot.app, baseColor: canvas);
    final pages = <(bool, Widget)>[
      (
        _tab == _MobileNavTab.hosts,
        PageVisibility(
          key: const ValueKey('mobile-page-hosts'),
          visible: _tab == _MobileNavTab.hosts,
          backdrop: pageBackdrop,
          child: _MobileHostsTab(
            active: _tab == _MobileNavTab.hosts,
            onOpenHost: _openHost,
            onOpenedTerminal: _openTerminalScreen,
            onGoLink: () => setState(() => _tab = _MobileNavTab.link),
            onAskAiry: _askAiry,
          ),
        ),
      ),
      if (_airyBuilt)
        (
          _tab == _MobileNavTab.airy,
          PageVisibility(
            key: const ValueKey('mobile-page-airy'),
            visible: _tab == _MobileNavTab.airy,
            appear: true,
            backdrop: pageBackdrop,
            child: _MobileAiryTab(onGoLink: () => setState(() => _tab = _MobileNavTab.link)),
          ),
        ),
      (
        _tab == _MobileNavTab.link,
        PageVisibility(
          key: const ValueKey('mobile-page-link'),
          visible: _tab == _MobileNavTab.link,
          backdrop: pageBackdrop,
          child: Column(
            children: [
              _MobileTabHeader(title: l.linkTitle),
              Expanded(
                child: MobileLinkPage(
                  active: _tab == _MobileNavTab.link,
                  onOpenedTerminal: _openTerminalScreen,
                  onOpenFiles: _openFiles,
                ),
              ),
            ],
          ),
        ),
      ),
      (
        _tab == _MobileNavTab.me,
        PageVisibility(
          key: const ValueKey('mobile-page-me'),
          visible: _tab == _MobileNavTab.me,
          backdrop: pageBackdrop,
          child: const _MobileMeTab(),
        ),
      ),
    ];

    final contentColumn = Column(
      children: [
        const MobileApprovalBanner(),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              for (final (shown, page) in pages)
                if (!shown) page,
              for (final (shown, page) in pages)
                if (shown) page,
            ],
          ),
        ),
        _AnimatedSessionCapsule(
          capsule: activeTab != null && activeSession != null
              ? _ActiveSessionCapsule(
                  tab: activeTab,
                  session: activeSession,
                  totalCount: state.tabs.length,
                  onTap: _openTerminalScreen,
                  onCycle: _workspace.cycle,
                  onClose: () => _workspace.closeTab(activeTab.id),
                )
              : null,
        ),
      ],
    );

    final navSurface = hasAppBg ? palette.surface.withValues(alpha: .88) : palette.surface;
    final shell = Stack(
      children: [
        Positioned.fill(
          child: BackgroundImageView(slot: BackgroundSlot.app, baseColor: canvas),
        ),
        Scaffold(
          key: const ValueKey('mobile-workspace'),
          backgroundColor: Colors.transparent,
          body: useRail
              ? Row(
                  children: [
                    ListenableBuilder(
                      listenable: Listenable.merge([linkClient, ?agentRuntime]),
                      builder: (context, _) {
                        final approvals = linkClient.pendingApprovals.length;
                        final airyAlert =
                            agentRuntime != null &&
                            (agentRuntime.busy || agentRuntime.approval != null || agentRuntime.hostApproval != null);
                        if (tokens.layered) {
                          return _MobileLayeredNavRail(
                            key: const ValueKey('mobile-nav-rail'),
                            selected: _tab,
                            airyAlert: airyAlert,
                            linkConnected: linkClient.connected,
                            approvals: approvals,
                            onSelect: (tab) => setState(() => _tab = tab),
                          );
                        }
                        return Material(
                          color: navSurface,
                          child: SafeArea(
                            right: false,
                            child: NavigationRail(
                              key: const ValueKey('mobile-nav-rail'),
                              minWidth: 76,
                              backgroundColor: Colors.transparent,
                              indicatorColor: palette.primary.withValues(alpha: .16),
                              labelType: NavigationRailLabelType.all,
                              leading: const Padding(
                                padding: EdgeInsets.only(top: Space.sm, bottom: Space.md),
                                child: BrandMark(size: 32),
                              ),
                              selectedIndex: _tab.index,
                              onDestinationSelected: (index) => setState(() => _tab = _MobileNavTab.values[index]),
                              destinations: [
                                NavigationRailDestination(
                                  icon: Icon(AppIcons.dns_outlined),
                                  selectedIcon: Icon(AppIcons.dns, color: palette.primary),
                                  label: Text(l.hosts),
                                ),
                                NavigationRailDestination(
                                  icon: Badge(
                                    isLabelVisible: airyAlert,
                                    backgroundColor: palette.primary,
                                    child: Icon(AppIcons.auto_awesome_outlined),
                                  ),
                                  selectedIcon: Badge(
                                    isLabelVisible: airyAlert,
                                    backgroundColor: palette.primary,
                                    child: Icon(AppIcons.auto_awesome_rounded, color: palette.primary),
                                  ),
                                  label: Text(l.mobileTabAiry),
                                ),
                                NavigationRailDestination(
                                  icon: Badge(
                                    isLabelVisible: approvals > 0 || linkClient.connected,
                                    backgroundColor: approvals > 0 ? scheme.error : palette.primary,
                                    label: approvals > 0 ? Text('$approvals') : null,
                                    child: Icon(AppIcons.phonelink_outlined),
                                  ),
                                  selectedIcon: Badge(
                                    isLabelVisible: approvals > 0 || linkClient.connected,
                                    backgroundColor: approvals > 0 ? scheme.error : palette.primary,
                                    label: approvals > 0 ? Text('$approvals') : null,
                                    child: Icon(AppIcons.phonelink, color: palette.primary),
                                  ),
                                  label: Text(l.linkTab),
                                ),
                                NavigationRailDestination(
                                  icon: Icon(AppIcons.person_outline_rounded),
                                  selectedIcon: Icon(AppIcons.person_rounded, color: palette.primary),
                                  label: Text(l.mobileTabMe),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    VerticalDivider(width: 1, thickness: 1, color: scheme.outlineVariant.withValues(alpha: .35)),
                    Expanded(child: SafeArea(left: false, child: contentColumn)),
                  ],
                )
              : SafeArea(bottom: false, child: contentColumn),
          bottomNavigationBar: useRail
              ? null
              : ListenableBuilder(
                  listenable: Listenable.merge([linkClient, ?agentRuntime]),
                  builder: (context, _) {
                    final approvals = linkClient.pendingApprovals.length;
                    final airyAlert =
                        agentRuntime != null &&
                        (agentRuntime.busy || agentRuntime.approval != null || agentRuntime.hostApproval != null);
                    if (tokens.layered) {
                      return _MobileLayeredNavBar(
                        key: const ValueKey('mobile-bottom-nav'),
                        selected: _tab,
                        airyAlert: airyAlert,
                        linkConnected: linkClient.connected,
                        approvals: approvals,
                        onSelect: (tab) => setState(() => _tab = tab),
                      );
                    }
                    return NavigationBar(
                      key: const ValueKey('mobile-bottom-nav'),
                      height: 64,
                      animationDuration: Motion.of(context, Motion.normal),
                      backgroundColor: navSurface,
                      indicatorColor: palette.primary.withValues(alpha: .16),
                      selectedIndex: _tab.index,
                      onDestinationSelected: (index) => setState(() => _tab = _MobileNavTab.values[index]),
                      destinations: [
                        NavigationDestination(
                          icon: Icon(AppIcons.dns_outlined),
                          selectedIcon: Icon(AppIcons.dns, color: palette.primary),
                          label: l.hosts,
                        ),
                        NavigationDestination(
                          icon: Badge(
                            isLabelVisible: airyAlert,
                            backgroundColor: palette.primary,
                            child: Icon(AppIcons.auto_awesome_outlined),
                          ),
                          selectedIcon: Badge(
                            isLabelVisible: airyAlert,
                            backgroundColor: palette.primary,
                            child: Icon(AppIcons.auto_awesome_rounded, color: palette.primary),
                          ),
                          label: l.mobileTabAiry,
                        ),
                        NavigationDestination(
                          icon: Badge(
                            isLabelVisible: approvals > 0 || linkClient.connected,
                            backgroundColor: approvals > 0 ? scheme.error : palette.primary,
                            label: approvals > 0 ? Text('$approvals') : null,
                            child: Icon(AppIcons.phonelink_outlined),
                          ),
                          selectedIcon: Badge(
                            isLabelVisible: approvals > 0 || linkClient.connected,
                            backgroundColor: approvals > 0 ? scheme.error : palette.primary,
                            label: approvals > 0 ? Text('$approvals') : null,
                            child: Icon(AppIcons.phonelink, color: palette.primary),
                          ),
                          label: l.linkTab,
                        ),
                        NavigationDestination(
                          icon: Icon(AppIcons.person_outline_rounded),
                          selectedIcon: Icon(AppIcons.person_rounded, color: palette.primary),
                          label: l.mobileTabMe,
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );

    return shell;
  }
}

class _MobileTabHeader extends StatelessWidget {
  const _MobileTabHeader({required this.title, this.leading, this.trailing});

  final String title;
  final Widget? leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final tokens = StyleTokens.of(context);
    final bar = Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: Space.lg),
      decoration: BoxDecoration(
        color: tokens.glass
            ? tokens.popupFill.first
            : tokens.layered
            ? tokens.canvas.withValues(alpha: .92)
            : palette.background.withValues(alpha: .82),
        border: Border(
          bottom: BorderSide(
            color: tokens.glass ? tokens.raisedEdge : scheme.outlineVariant.withValues(alpha: .28),
          ),
        ),
      ),
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: Space.sm)],
          Expanded(
            child: Text(
              title,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          ?trailing,
        ],
      ),
    );
    if (!tokens.glass) return bar;
    return ClipRect(
      child: BackdropFilter(filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20), child: bar),
    );
  }
}

/// Smoothly reveals the active-session capsule on open and collapses it on close without dropping its last content
/// mid-transition.
class _AnimatedSessionCapsule extends StatefulWidget {
  const _AnimatedSessionCapsule({required this.capsule});

  final Widget? capsule;

  @override
  State<_AnimatedSessionCapsule> createState() => _AnimatedSessionCapsuleState();
}

class _AnimatedSessionCapsuleState extends State<_AnimatedSessionCapsule> {
  Widget? _last;

  @override
  void initState() {
    super.initState();
    _last = widget.capsule;
  }

  @override
  void didUpdateWidget(_AnimatedSessionCapsule old) {
    super.didUpdateWidget(old);
    if (widget.capsule != null) _last = widget.capsule;
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.capsule ?? _last;
    if (child == null) return const SizedBox.shrink();
    return Reveal(open: widget.capsule != null, appear: true, child: child);
  }
}

/// Floating active-session pill hovering above the bottom navigation bar; tap to jump back to terminal,
/// swipe horizontally to cycle open sessions.
class _ActiveSessionCapsule extends StatelessWidget {
  const _ActiveSessionCapsule({
    required this.tab,
    required this.session,
    required this.totalCount,
    required this.onTap,
    required this.onCycle,
    required this.onClose,
  });

  final WorkspaceTab tab;
  final TerminalSession session;
  final int totalCount;
  final VoidCallback onTap;
  final ValueChanged<int> onCycle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final tag = session.linkTarget == null
        ? l.mobileDirectTag
        : session.linkTarget!.kind == LinkTerminalKind.mirror
        ? l.linkMirrorTag
        : l.linkProxyTag;

    final tokens = StyleTokens.of(context);
    final radius = tokens.glass ? Radii.pill : 16.0;
    final body = InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        height: 48,
        child: Padding(
          padding: const EdgeInsets.only(left: Space.md, right: Space.xs),
          child: Row(
            children: [
              ListenableBuilder(listenable: session, builder: (_, _) => SessionStatusIcon(session.status)),
              const SizedBox(width: Space.sm),
              Expanded(
                child: AnimatedSwitcher(
                  duration: Motion.of(context, Motion.quick),
                  switchInCurve: Motion.enter,
                  switchOutCurve: Motion.exit,
                  layoutBuilder: (current, previous) =>
                      Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                  child: PrivacyText(
                    session.title,
                    key: ValueKey(tab.id),
                    style: Theme.of(context).textTheme.titleSmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: palette.primary.withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(Radii.pill),
                ),
                child: Text(
                  totalCount > 1 ? '$tag · $totalCount' : tag,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(color: palette.primary),
                ),
              ),
              IconButton(
                tooltip: l.close,
                visualDensity: VisualDensity.compact,
                icon: Icon(AppIcons.close_rounded, size: 18, color: scheme.onSurfaceVariant),
                onPressed: onClose,
              ),
            ],
          ),
        ),
      ),
    );

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: MobileSize.contentMaxWidth),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.sm),
          child: GestureDetector(
            onHorizontalDragEnd: (details) {
              final vx = details.primaryVelocity ?? 0;
              if (totalCount > 1 && vx.abs() > 140) {
                onCycle(vx < 0 ? 1 : -1);
              }
            },
            child: tokens.layered
                ? RaisedSurface(
                    key: const ValueKey('mobile-session-capsule'),
                    radius: radius,
                    lift: 1.4,
                    ring: tokens.glass ? null : List.filled(2, palette.primary.withValues(alpha: .38)),
                    child: Material(
                      type: MaterialType.transparency,
                      borderRadius: BorderRadius.circular(radius),
                      clipBehavior: Clip.antiAlias,
                      child: body,
                    ),
                  )
                : Material(
                    key: const ValueKey('mobile-session-capsule'),
                    color: palette.raised,
                    elevation: 2,
                    borderRadius: BorderRadius.circular(16),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: palette.primary.withValues(alpha: .35)),
                      ),
                      child: body,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

/// Tab 0: Mobile-native Hosts view (live desktop mirror strip + quick-connect + groups + touch host cards).
class _MobileHostsTab extends ConsumerStatefulWidget {
  const _MobileHostsTab({
    required this.active,
    required this.onOpenHost,
    required this.onOpenedTerminal,
    required this.onGoLink,
    required this.onAskAiry,
  });

  final bool active;
  final ValueChanged<Host> onOpenHost;
  final VoidCallback onOpenedTerminal;
  final VoidCallback onGoLink;
  final ValueChanged<String> onAskAiry;

  @override
  ConsumerState<_MobileHostsTab> createState() => _MobileHostsTabState();
}

class _MobileHostsTabState extends ConsumerState<_MobileHostsTab> {
  final _search = TextEditingController();
  var _group = '';
  Timer? _expiryTimer;
  Duration? _expiryInterval;

  void _syncExpiryTimer(List<Host> hosts) {
    final next = widget.active ? hostExpiryRefreshInterval(hosts) : null;
    if (next == _expiryInterval && (next == null) == (_expiryTimer == null)) return;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _expiryInterval = next;
    if (next != null) {
      _expiryTimer = Timer(next, () {
        _expiryTimer = null;
        _expiryInterval = null;
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _openHostEditor([Host? host]) {
    unawaited(
      Navigator.of(context).push<void>(
        appPageRoute<void>(
          context,
          builder: (_) => Scaffold(
            body: SafeArea(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: MobileSize.contentMaxWidth),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                    child: HostForm(host: host, group: _group),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _deleteHost(Host host) async {
    final l = AppLocalizations.of(context);
    final hosts = ref.read(hostsProvider.notifier);
    final revision = hosts.revision;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(l.deleteHost(PrivacyScope.mask(context, host.title))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await hosts.delete(host, expectedRevision: revision);
    } on HostInUse catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l.hostInUse(e.references.join(', ')))));
      }
    }
  }

  void _openHostActions(Host host) {
    final l = AppLocalizations.of(context);
    final link = ref.read(linkClientControllerProvider);
    final scheme = Theme.of(context).colorScheme;
    unawaited(
      showAppBottomSheet<void>(
        context: context,
        builder: (sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(AppIcons.terminal_rounded),
                title: Text(l.connect),
                onTap: () {
                  Navigator.pop(sheetContext);
                  widget.onOpenHost(host);
                },
              ),
              ListTile(
                leading: Icon(AppIcons.folder_outlined),
                title: Text(l.files),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(
                    Navigator.of(context).push<void>(
                      appPageRoute<void>(
                        context,
                        builder: (routeContext) => MobileFilesPage(
                          host: host,
                          onAskAiry: (prompt) {
                            Navigator.of(routeContext).pop();
                            widget.onAskAiry(prompt);
                          },
                        ),
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                leading: Icon(AppIcons.monitor_heart_outlined),
                title: Text(l.monitor),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(
                    showAppBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) =>
                          FractionallySizedBox(heightFactor: 0.72, child: MonitorPanel(host: host, active: true)),
                    ),
                  );
                },
              ),
              ListTile(
                leading: Icon(AppIcons.copy_rounded),
                title: Text(l.copyAddress),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(Clipboard.setData(ClipboardData(text: host.address)));
                },
              ),
              if (link.connected && !host.transient)
                ListTile(
                  leading: Icon(AppIcons.desktop_windows_outlined),
                  title: Text(l.mobileHandoffToDesktop),
                  onTap: () async {
                    Navigator.pop(sheetContext);
                    final ok = await link.handoffHostToDesktop(host.id.value);
                    if (ok && mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l.mobileHandoffSent)));
                    }
                  },
                ),
              ListTile(
                leading: Icon(host.pinned ? AppIcons.push_pin_outlined : AppIcons.push_pin_rounded),
                title: Text(host.pinned ? l.unpin : l.pin),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(ref.read(hostsProvider.notifier).setPinned(host, !host.pinned));
                },
              ),
              ListTile(
                leading: Icon(AppIcons.edit_outlined),
                title: Text(l.edit),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _openHostEditor(host);
                },
              ),
              ListTile(
                leading: Icon(AppIcons.delete_outline, color: scheme.error),
                title: Text(l.delete, style: TextStyle(color: scheme.error)),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(_deleteHost(host));
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final allHosts = ref.watch(hostsProvider).where((h) => !h.transient).toList();
    final now = DateTime.now();
    _syncExpiryTimer(allHosts);
    final dueHosts = hostsNeedingRenewal(allHosts, now: now);
    final linkClient = ref.watch(linkClientControllerProvider);

    final groups = <String>{
      for (final h in allHosts)
        if (h.group.isNotEmpty) h.group,
    }.toList()..sort();
    if (_group.isNotEmpty && !groups.contains(_group)) _group = '';

    final q = _search.text.trim().toLowerCase();
    final filtered =
        allHosts.where((h) {
          if (_group.isNotEmpty && h.group != _group) return false;
          if (q.isEmpty) return true;
          return h.title.toLowerCase().contains(q) ||
              h.target.toLowerCase().contains(q) ||
              h.group.toLowerCase().contains(q) ||
              h.tags.any((t) => t.toLowerCase().contains(q));
        }).toList()..sort((a, b) {
          if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        });

    final quickHosts = q.isNotEmpty
        ? const <Host>[]
        : (allHosts.where((h) => h.pinned || h.lastUsed != null).toList()..sort((a, b) {
                if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
                final al = a.lastUsed, bl = b.lastUsed;
                if (al != null && bl != null) return bl.compareTo(al);
                return al != null ? -1 : 1;
              }))
              .take(6)
              .toList();

    return Column(
      key: const ValueKey('mobile-hosts-tab'),
      children: [
        _MobileTabHeader(
          leading: const BrandMark(size: 26),
          title: l.hosts,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Builder(
                builder: (context) {
                  final privacyMode = ref.watch(settingsProvider.select((s) => s.privacyMode));
                  return IconButton(
                    key: const ValueKey('mobile-privacy-mode-toggle'),
                    tooltip: privacyMode ? l.privacyModeDisable : l.privacyModeEnable,
                    icon: Icon(
                      privacyMode ? AppIcons.visibility_off_outlined : AppIcons.visibility_outlined,
                      size: 20,
                      color: privacyMode ? palette.primary : scheme.onSurfaceVariant,
                    ),
                    onPressed: () =>
                        unawaited(ref.read(settingsProvider.notifier).set(SettingKeys.privacyMode, !privacyMode)),
                  );
                },
              ),
              IconButton(
                key: const ValueKey('mobile-add-host-button'),
                tooltip: l.newHost,
                icon: Icon(AppIcons.add_rounded, size: 24, color: palette.primary),
                onPressed: () => _openHostEditor(),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListenableBuilder(
            listenable: linkClient,
            builder: (context, _) {
              final desktopSessions = linkClient.connected ? linkClient.desktopSessions : const <LinkSessionSummary>[];
              final desktopLocalShells = linkClient.connected
                  ? linkClient.desktopLocalShells
                  : const <LinkLocalShellSummary>[];
              if (allHosts.isEmpty && desktopSessions.isEmpty && desktopLocalShells.isEmpty) {
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                  child: BrandEmptyState(
                    active: widget.active,
                    child: Wrap(
                      spacing: Space.sm,
                      runSpacing: Space.sm,
                      alignment: WrapAlignment.center,
                      children: [
                        FilledButton.icon(
                          style: FilledButton.styleFrom(minimumSize: const Size(0, 46)),
                          onPressed: () => _openHostEditor(),
                          icon: Icon(AppIcons.add_rounded, size: 18),
                          label: Text(l.newHost),
                        ),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 46)),
                          onPressed: widget.onGoLink,
                          icon: Icon(AppIcons.phonelink_outlined, size: 18),
                          label: Text(l.linkTitle),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return LayoutBuilder(
                builder: (context, constraints) {
                  final inset = MobileSize.contentInset(constraints.maxWidth, maxWidth: MobileSize.wideContentMaxWidth);
                  final columns = constraints.maxWidth >= MobileSize.threeColumnBreakpoint
                      ? 3
                      : constraints.maxWidth >= MobileSize.gridBreakpoint
                      ? 2
                      : 1;
                  return ListView(
                    padding: EdgeInsets.fromLTRB(inset, Space.md, inset, Space.xl),
                    children: [
                      if (dueHosts.isNotEmpty) ...[
                        HostExpirySummary(hosts: dueHosts, now: now),
                        const SizedBox(height: Space.sm),
                      ],
                      if (allHosts.isNotEmpty) ...[
                        Builder(
                          builder: (context) {
                            final tokens = StyleTokens.of(context);
                            final field = TextField(
                              key: const ValueKey('mobile-hosts-search'),
                              controller: _search,
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                prefixIcon: Icon(AppIcons.search_rounded, size: 20),
                                suffixIcon: q.isEmpty
                                    ? null
                                    : IconButton(
                                        icon: Icon(AppIcons.close_rounded, size: 18),
                                        onPressed: () {
                                          _search.clear();
                                          setState(() {});
                                        },
                                      ),
                                hintText: l.searchHint,
                                filled: !tokens.layered,
                                fillColor: tokens.layered ? Colors.transparent : palette.surface,
                                contentPadding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
                                border: tokens.layered
                                    ? InputBorder.none
                                    : OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(14),
                                        borderSide: BorderSide.none,
                                      ),
                                enabledBorder: tokens.layered
                                    ? InputBorder.none
                                    : OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(14),
                                        borderSide: BorderSide.none,
                                      ),
                                focusedBorder: tokens.layered
                                    ? InputBorder.none
                                    : OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(14),
                                        borderSide: BorderSide(color: scheme.primary, width: 1.5),
                                      ),
                              ),
                            );
                            return tokens.layered
                                ? SunkenSurface(radius: tokens.glass ? Radii.pill : 14, child: field)
                                : field;
                          },
                        ),
                        const SizedBox(height: Space.md),
                      ],
                      if (desktopSessions.isNotEmpty || desktopLocalShells.isNotEmpty) ...[
                        Row(
                          children: [
                            Icon(AppIcons.desktop_windows_outlined, size: 16, color: palette.primary),
                            const SizedBox(width: Space.xs),
                            Text(l.linkDesktopTerminals, style: Theme.of(context).textTheme.labelLarge),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        SizedBox(
                          height: 48,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: desktopSessions.length + desktopLocalShells.length,
                            separatorBuilder: (_, _) => const SizedBox(width: Space.sm),
                            itemBuilder: (context, index) {
                              final tokens = StyleTokens.of(context);
                              final pillRadius = tokens.glass ? Radii.pill : 16.0;
                              Widget wrapPill({
                                required Color borderColor,
                                required VoidCallback onTap,
                                VoidCallback? onLongPress,
                                required Widget child,
                              }) {
                                final inner = InkWell(
                                  borderRadius: BorderRadius.circular(pillRadius),
                                  onTap: onTap,
                                  onLongPress: onLongPress,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: Space.md),
                                    child: Center(child: child),
                                  ),
                                );
                                if (tokens.layered) {
                                  return RaisedSurface(
                                    radius: pillRadius,
                                    ring: tokens.glass ? null : List.filled(2, borderColor),
                                    child: Material(
                                      type: MaterialType.transparency,
                                      borderRadius: BorderRadius.circular(pillRadius),
                                      clipBehavior: Clip.antiAlias,
                                      child: inner,
                                    ),
                                  );
                                }
                                return Material(
                                  color: palette.surface,
                                  borderRadius: BorderRadius.circular(16),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(color: borderColor),
                                    ),
                                    child: inner,
                                  ),
                                );
                              }

                              if (index < desktopSessions.length) {
                                final s = desktopSessions[index];
                                return wrapPill(
                                  borderColor: palette.primary.withValues(alpha: .35),
                                  onTap: () async {
                                    if (s.status != 'connected') {
                                      final ok = await linkClient.connectDesktopSession(s.sessionId);
                                      if (!ok || !mounted) return;
                                    }
                                    linkClient.openMirroredSessionInWorkspace(s);
                                    widget.onOpenedTerminal();
                                  },
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        s.isLocal ? AppIcons.terminal_rounded : AppIcons.dns_outlined,
                                        size: 16,
                                        color: palette.primary,
                                      ),
                                      const SizedBox(width: Space.xs),
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 160),
                                        child: Text(
                                          s.title,
                                          style: Theme.of(context).textTheme.labelLarge,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              }
                              final shell = desktopLocalShells[index - desktopSessions.length];
                              return wrapPill(
                                borderColor: scheme.outlineVariant.withValues(alpha: .45),
                                onTap: () {
                                  linkClient.openProxiedLocalInWorkspace(shell);
                                  widget.onOpenedTerminal();
                                },
                                onLongPress: () async {
                                  final summary = await linkClient.openLocalOnDesktopForMirror(shell.shellId);
                                  if (summary == null || !mounted) return;
                                  linkClient.openMirroredSessionInWorkspace(summary);
                                  widget.onOpenedTerminal();
                                },
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(AppIcons.add_rounded, size: 16, color: palette.primary),
                                    const SizedBox(width: 2),
                                    Text(shell.name, style: Theme.of(context).textTheme.labelLarge),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: Space.md),
                      ],
                      if (quickHosts.isNotEmpty && allHosts.length > 3) ...[
                        Text(l.mobileQuickConnect, style: Theme.of(context).textTheme.labelLarge),
                        const SizedBox(height: Space.sm),
                        SizedBox(
                          height: 44,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: quickHosts.length,
                            separatorBuilder: (_, _) => const SizedBox(width: Space.sm),
                            itemBuilder: (context, index) {
                              final host = quickHosts[index];
                              return Center(
                                child: _MobilePillChip(
                                  icon: host.pinned ? AppIcons.push_pin_rounded : AppIcons.bolt_rounded,
                                  iconColor: palette.primary,
                                  label: PrivacyText(host.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  raised: true,
                                  onTap: () => widget.onOpenHost(host),
                                ),
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: Space.md),
                      ],
                      if (groups.isNotEmpty) ...[
                        SizedBox(
                          height: 38,
                          child: ListView(
                            scrollDirection: Axis.horizontal,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(right: Space.xs),
                                child: Center(
                                  child: _MobilePillChip(
                                    label: Text(l.mobileAllGroups),
                                    selected: _group.isEmpty,
                                    onTap: () => setState(() => _group = ''),
                                  ),
                                ),
                              ),
                              for (final g in groups)
                                Padding(
                                  padding: const EdgeInsets.only(right: Space.xs),
                                  child: Center(
                                    child: _MobilePillChip(
                                      label: Text(g),
                                      selected: _group == g,
                                      onTap: () => setState(() => _group = g),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: Space.md),
                      ],
                      if (filtered.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: Space.xl),
                          child: Center(
                            child: Text(
                              l.noMatches,
                              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ),
                        )
                      else if (columns > 1)
                        for (var i = 0; i < filtered.length; i += columns)
                          Padding(
                            padding: const EdgeInsets.only(bottom: Space.sm),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (var col = 0; col < columns; col++) ...[
                                  if (col > 0) const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: i + col < filtered.length
                                        ? _hostCard(context, filtered[i + col], now)
                                        : const SizedBox.shrink(),
                                  ),
                                ],
                              ],
                            ),
                          )
                      else
                        for (final host in filtered)
                          Padding(
                            padding: const EdgeInsets.only(bottom: Space.sm),
                            child: _hostCard(context, host, now),
                          ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _hostCard(BuildContext context, Host host, DateTime now) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final tokens = StyleTokens.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = tokens.glass ? 20.0 : 16.0;
    final expiryStatus = hostExpiryStatus(host, now: now);
    final expiryTone = hostExpiryTone(context, expiryStatus);
    final expiryBadge = hostExpiryBadgeText(l, host, now: now);
    final avatar = tokens.layered
        ? RaisedSurface(
            width: 40,
            height: 40,
            radius: tokens.glass ? 13 : 12,
            alignment: Alignment.center,
            shadows: const [],
            fill: List.filled(2, dark ? palette.primary.withValues(alpha: .18) : Color.lerp(scheme.surface, palette.primary, .1)!),
            ring: List.filled(2, palette.primary.withValues(alpha: dark ? .24 : .16)),
            child: Icon(AppIcons.dns_outlined, size: 20, color: palette.primary),
          )
        : Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: palette.primary.withValues(alpha: .12),
              borderRadius: BorderRadius.circular(12),
            ),
            alignment: Alignment.center,
            child: Icon(AppIcons.dns_outlined, size: 20, color: palette.primary),
          );
    final content = InkWell(
      key: ValueKey('mobile-host-${host.id.value}'),
      borderRadius: BorderRadius.circular(radius),
      onTap: () => widget.onOpenHost(host),
      onLongPress: () => _openHostActions(host),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.sm),
        child: Row(
          children: [
            avatar,
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LayoutBuilder(
                    builder: (context, constraints) => Row(
                      children: [
                        Flexible(
                          child: PrivacyText(
                            host.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        if (host.pinned) ...[
                          const SizedBox(width: 4),
                          Icon(AppIcons.push_pin_rounded, size: 13, color: palette.primary),
                        ],
                        if (expiryBadge != null) ...[
                          const SizedBox(width: Space.sm),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: (constraints.maxWidth * 0.5).clamp(0, double.infinity),
                            ),
                            child: Text(
                              expiryBadge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: expiryTone),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 2),
                  PrivacyText(
                    host.target,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, Theme.of(context).textTheme.bodySmall),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: l.more,
              icon: Icon(AppIcons.more_vert_rounded, size: 20, color: scheme.onSurfaceVariant),
              onPressed: () => _openHostActions(host),
            ),
          ],
        ),
      ),
    );
    if (tokens.layered) {
      return RaisedSurface(
        radius: radius,
        child: Material(
          type: MaterialType.transparency,
          borderRadius: BorderRadius.circular(radius - 1),
          clipBehavior: Clip.antiAlias,
          child: content,
        ),
      );
    }
    return Material(
      color: palette.surface.withValues(alpha: .9),
      borderRadius: BorderRadius.circular(16),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: .35)),
        ),
        child: content,
      ),
    );
  }
}

/// Tab 1: Mobile-first Airy AI Ops hub with quick ops intent chips + desktop AI config sync shortcut.
class _MobileAiryTab extends ConsumerStatefulWidget {
  const _MobileAiryTab({required this.onGoLink});

  final VoidCallback onGoLink;

  @override
  ConsumerState<_MobileAiryTab> createState() => _MobileAiryTabState();
}

class _MobileAiryTabState extends ConsumerState<_MobileAiryTab> {
  /// Null follows the link: the desktop's Airy while connected, this phone's otherwise.
  bool? _desktop;

  void _seedPrompt(WidgetRef ref, String prompt) {
    ref.read(agentComposerProvider.notifier).setGoal(prompt);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    final aiConfig = ref.watch(aiConfigurationProvider);
    final linkClient = ref.watch(linkClientControllerProvider);

    final quickOps = [
      (label: l.mobileAiQuickSystem, icon: AppIcons.speed_rounded),
      (label: l.mobileAiQuickDisk, icon: AppIcons.storage_rounded),
      (label: l.mobileAiQuickLogs, icon: AppIcons.article_outlined),
      (label: l.mobileAiQuickPorts, icon: AppIcons.lan_outlined),
    ];

    final desktop = linkClient.connected && (_desktop ?? true);
    return Column(
      key: const ValueKey('mobile-airy-tab'),
      children: [
        _MobileTabHeader(
          leading: Icon(AppIcons.auto_awesome_rounded, size: 22, color: palette.primary),
          title: l.mobileTabAiry,
          trailing: ListenableBuilder(
            listenable: linkClient,
            builder: (context, _) {
              if (linkClient.connected) {
                return AppSegmented<bool>(
                  segments: {true: l.mobileAiryDesktop, false: l.mobileAiryThisPhone},
                  selected: desktop,
                  onChanged: (value) => setState(() => _desktop = value),
                );
              }
              if (aiConfig.profile != null) return const SizedBox.shrink();
              return TextButton.icon(
                onPressed: () => unawaited(linkClient.pullConfigSync()),
                icon: Icon(AppIcons.sync_rounded, size: 16),
                label: Text(l.mobileSyncAiFromDesktop),
              );
            },
          ),
        ),
        Expanded(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: MobileSize.wideContentMaxWidth),
              child: desktop
                  ? const RemoteAiryPanel()
                  : Column(
                      children: [
                        SizedBox(
                          height: 46,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.xs),
                            itemCount: quickOps.length,
                            separatorBuilder: (_, _) => const SizedBox(width: Space.xs),
                            itemBuilder: (context, index) {
                              final op = quickOps[index];
                              return Center(
                                child: _MobilePillChip(
                                  icon: op.icon,
                                  iconColor: palette.primary,
                                  label: Text(op.label),
                                  raised: true,
                                  onTap: () => _seedPrompt(ref, op.label),
                                ),
                              );
                            },
                          ),
                        ),
                        const Expanded(
                          child: Padding(
                            padding: EdgeInsets.symmetric(horizontal: Space.xs),
                            child: AgentPanel(),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Tab 3: Native mobile grouped "Me" settings & tools page (replaces desktop SettingsDialog on phone).
class _MobileMeTab extends ConsumerWidget {
  const _MobileMeTab();

  void _pushTool(
    BuildContext context,
    String title,
    Widget child, {
    EdgeInsets padding = const EdgeInsets.symmetric(horizontal: Space.md),
  }) {
    unawaited(
      Navigator.of(context).push<void>(
        appPageRoute<void>(
          context,
          builder: (_) => Scaffold(
            appBar: AppBar(title: Text(title)),
            body: SafeArea(
              child: Padding(padding: padding, child: child),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final settings = ref.watch(settingsProvider);
    final writer = ref.read(settingsProvider.notifier);

    final fontSize = settings.fontSize;
    final haptics = settings.get(SettingKeys.mobileHaptics);
    final keepAwake = settings.get(SettingKeys.mobileKeepScreenOn);
    final keepAlive = settings.get(SettingKeys.mobileKeepAlive);
    final biometricLock = settings.get(SettingKeys.mobileBiometricLock);

    Widget choice<T>(String label, T value, List<AppOption<T>> options, ValueChanged<T> onChanged) => Row(
      children: [
        Expanded(child: Text(label)),
        const SizedBox(width: Space.sm),
        Expanded(
          child: Semantics(
            label: label,
            child: AppSelect(value: value, options: options, onChanged: onChanged),
          ),
        ),
      ],
    );

    Widget group(List<Widget> rows) => _SettingsGroupCard(
      padding: EdgeInsets.zero,
      child: ListTileTheme.merge(
        minTileHeight: MobileSize.touchTarget,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, row) in rows.indexed) ...[
              if (i > 0) const Divider(indent: Space.md, endIndent: Space.md),
              row,
            ],
          ],
        ),
      ),
    );

    Widget section(String title) => Padding(
      padding: const EdgeInsets.only(left: Space.xs, bottom: Space.xs),
      child: Text(title, style: Theme.of(context).textTheme.labelLarge),
    );

    final scales = {.8, .9, 1.0, 1.1, 1.25, 1.5, settings.uiScale}.toList()..sort();

    final brandCard = _SettingsGroupCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Space.sm,
            runSpacing: Space.xs,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const BrandMark(size: 36),
                  const SizedBox(width: Space.sm),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Sshairy', style: Theme.of(context).textTheme.titleMedium),
                      Text('v$appVersion', style: mono(context, Theme.of(context).textTheme.bodySmall)),
                    ],
                  ),
                ],
              ),
              if (isMobilePlatform) const UpdateCheckControl(alignment: WrapAlignment.end, compact: true),
            ],
          ),
          if (isMobilePlatform) ...[
            const SizedBox(height: Space.xs),
            choice(l.updateRoute, settings.get(SettingKeys.updateRoute), [
              AppOption(UpdateRoute.auto, l.updateRouteAuto),
              const AppOption(UpdateRoute.github, 'GitHub'),
              AppOption(UpdateRoute.mirror, l.updateRouteMirror),
            ], (v) => unawaited(writer.set(SettingKeys.updateRoute, v))),
          ],
          const SizedBox(height: Space.sm),
          _MobileStylePicker(
            selected: settings.interfaceStyle,
            onSelect: (style) => unawaited(writer.set(SettingKeys.interfaceStyle, style)),
          ),
          const SizedBox(height: Space.sm),
          LayoutBuilder(
            builder: (context, constraints) {
              const accents = Accent.values;
              final columns = constraints.maxWidth >= accents.length * MobileSize.touchTarget ? accents.length : 3;
              return Column(
                children: [
                  for (var start = 0; start < accents.length; start += columns)
                    Row(
                      children: [
                        for (final accent in accents.skip(start).take(columns))
                          Expanded(
                            child: Tooltip(
                              message: accent.label(l),
                              child: Semantics(
                                selected: settings.accent == accent,
                                child: InkWell(
                                  key: ValueKey('mobile-accent-${accent.name}'),
                                  borderRadius: BorderRadius.circular(Radii.pill),
                                  onTap: () => unawaited(writer.set(SettingKeys.accent, accent)),
                                  child: SizedBox(
                                    height: MobileSize.touchTarget,
                                    child: Center(
                                      child: AnimatedContainer(
                                        duration: Motion.of(context, Motion.quick),
                                        curve: Motion.move,
                                        width: Space.xxl,
                                        height: Space.xxl,
                                        decoration: BoxDecoration(
                                          color: accent.of(brightness),
                                          shape: BoxShape.circle,
                                          border: settings.accent == accent
                                              ? Border.all(color: scheme.onSurface, width: 2)
                                              : null,
                                        ),
                                        child: settings.accent == accent
                                            ? Icon(AppIcons.check_rounded, size: 16, color: onColor(accent.of(brightness)))
                                            : null,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: Space.sm),
          choice(l.theme, settings.themeMode, [
            AppOption(ThemeMode.system, l.themeSystem),
            AppOption(ThemeMode.light, l.themeLight),
            AppOption(ThemeMode.dark, l.themeDark),
          ], (v) => unawaited(writer.set(SettingKeys.themeMode, v))),
          const SizedBox(height: Space.xs),
          choice(l.uiScale, settings.uiScale, [
            for (final scale in scales) AppOption(scale, '${(scale * 100).round()}%'),
          ], (v) => unawaited(writer.set(SettingKeys.uiScale, v))),
          const SizedBox(height: Space.xs),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Space.sm,
            runSpacing: Space.xs,
            children: [
              Text(l.motion),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Semantics(
                  label: l.motion,
                  child: AppSegmented<MotionLevel>(
                    key: const ValueKey('mobile-motion-setting'),
                    segments: {
                      MotionLevel.off: l.off,
                      MotionLevel.light: l.motionLight,
                      MotionLevel.full: l.motionFull,
                    },
                    selected: settings.motion,
                    onChanged: (v) => unawaited(writer.set(SettingKeys.motion, v)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.xs),
          choice<String?>(l.language, settings.locale, [
            AppOption(null, l.themeSystem),
            AppOption('zh', l.langZh),
            AppOption('en', l.langEn),
          ], (v) => unawaited(writer.set(SettingKeys.locale, v))),
        ],
      ),
    );

    final backgroundCard = _SettingsGroupCard(
      key: const ValueKey('mobile-background-settings'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.appBackgroundImage, style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: Space.sm),
          const BackgroundImageControls(slot: BackgroundSlot.app),
          const Divider(height: Space.lg),
          Text(l.terminalBackgroundImage, style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: Space.sm),
          const BackgroundImageControls(slot: BackgroundSlot.terminal),
        ],
      ),
    );

    final terminalSection = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        section(l.mobileTerminalSection),
        group([
          Padding(
            padding: const EdgeInsets.all(Space.md),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(child: Text(l.fontSize)),
                    Text('${fontSize.round()} pt', style: mono(context, Theme.of(context).textTheme.labelMedium)),
                  ],
                ),
                Slider(
                  min: 8,
                  max: 32,
                  divisions: 24,
                  value: fontSize.clamp(8.0, 32.0),
                  onChanged: (v) => unawaited(writer.set(SettingKeys.fontSize, v.roundToDouble())),
                ),
                choice(l.cursorShape, settings.get(SettingKeys.cursorShape), [
                  AppOption(CursorShape.block, l.cursorBlock),
                  AppOption(CursorShape.underline, l.cursorUnderline),
                  AppOption(CursorShape.bar, l.cursorBar),
                ], (v) => unawaited(writer.set(SettingKeys.cursorShape, v))),
              ],
            ),
          ),
          _MobileSwitchRow(
            title: l.mobileHaptics,
            value: haptics,
            onChanged: (v) => unawaited(writer.set(SettingKeys.mobileHaptics, v)),
          ),
          _MobileSwitchRow(
            title: l.mobileKeepScreenOn,
            value: keepAwake,
            onChanged: (v) => unawaited(writer.set(SettingKeys.mobileKeepScreenOn, v)),
          ),
          _MobileSwitchRow(
            title: l.confirmFileDrop,
            value: settings.get(SettingKeys.confirmFileDrop),
            onChanged: (v) => unawaited(writer.set(SettingKeys.confirmFileDrop, v)),
          ),
          _MobileSwitchRow(
            title: l.snippetsCollapsedByDefault,
            value: settings.get(SettingKeys.snippetsCollapsedByDefault),
            onChanged: (v) => unawaited(writer.set(SettingKeys.snippetsCollapsedByDefault, v)),
          ),
          _MobileSwitchRow(
            title: l.completionPopupDraggable,
            value: settings.get(SettingKeys.completionPopupDraggable),
            onChanged: (v) => unawaited(writer.set(SettingKeys.completionPopupDraggable, v)),
          ),
          Padding(
            padding: const EdgeInsets.all(Space.md),
            child: Column(
              children: [
                if (settings.get(SettingKeys.completionPopupDraggable))
                  choice(l.completionPopupPosition, settings.get(SettingKeys.completionPopupRememberPosition), [
                    AppOption(false, l.completionPopupTemporary),
                    AppOption(true, l.completionPopupSession),
                  ], (v) => unawaited(writer.set(SettingKeys.completionPopupRememberPosition, v))),
                Row(
                  children: [
                    Expanded(child: Text(l.completionPopupOpacity)),
                    Text('${(settings.get(SettingKeys.completionPopupOpacity) * 100).round()}%'),
                  ],
                ),
                Slider(
                  min: SettingKeys.completionPopupOpacity.min,
                  max: SettingKeys.completionPopupOpacity.max,
                  divisions: 14,
                  value: settings.get(SettingKeys.completionPopupOpacity),
                  onChanged: (v) => unawaited(writer.set(SettingKeys.completionPopupOpacity, v)),
                ),
              ],
            ),
          ),
          _MobileSwitchRow(
            title: l.completionTranslation,
            value: settings.get(SettingKeys.completionTranslation),
            onChanged: (v) => unawaited(writer.set(SettingKeys.completionTranslation, v)),
          ),
        ]),
      ],
    );

    final securityAndToolsSection = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        section(l.mobileSecuritySection),
        group([
          _MobileSwitchRow(
            key: const ValueKey('mobile-privacy-mode-switch'),
            title: l.privacyMode,
            subtitle: l.privacyModeHint,
            value: settings.privacyMode,
            onChanged: (v) => unawaited(writer.set(SettingKeys.privacyMode, v)),
          ),
          _MobileSwitchRow(
            title: l.mobileKeepAlive,
            value: keepAlive,
            onChanged: (v) async {
              if (v && !isHarmonyPlatform) await MobilePlatform.requestNotificationPermission();
              await writer.set(SettingKeys.mobileKeepAlive, v);
            },
          ),
          _MobileSwitchRow(
            title: l.mobileBiometricLock,
            value: biometricLock,
            onChanged: (v) async {
              if (v && isMobilePlatform) {
                final can = await MobilePlatform.canAuthenticateBiometric();
                if (!can) return;
                final ok = await MobilePlatform.authenticateBiometric(title: l.mobileUnlockPrompt);
                if (!ok) return;
              }
              await writer.set(SettingKeys.mobileBiometricLock, v);
            },
          ),
        ]),
        const SizedBox(height: Space.md),
        group([
          ListTile(
            leading: Icon(AppIcons.key_outlined),
            title: Text(l.keys),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(context, l.keys, const KeysPanel(), padding: const EdgeInsets.all(Space.md)),
          ),
          ListTile(
            leading: Icon(AppIcons.verified_user_outlined),
            title: Text(l.trustedKeys),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(
              context,
              l.trustedKeys,
              SingleChildScrollView(
                padding: const EdgeInsets.all(Space.lg),
                child: trustSettingsSection.build(context),
              ),
              padding: EdgeInsets.zero,
            ),
          ),
          ListTile(
            leading: Icon(AppIcons.alt_route_rounded),
            title: Text(l.proxies),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(context, l.proxies, const ProxyPanel()),
          ),
          ListTile(
            leading: Icon(AppIcons.swap_horiz_rounded),
            title: Text(l.portForwarding),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(context, l.portForwarding, const ForwardingPanel()),
          ),
        ]),
        const SizedBox(height: Space.md),
        group([
          ListTile(
            leading: Icon(AppIcons.auto_awesome_outlined, color: palette.primary),
            title: Text(l.aiConfigTitle),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(
              context,
              l.aiConfigTitle,
              const SingleChildScrollView(padding: EdgeInsets.all(Space.lg), child: AiSettings()),
              padding: EdgeInsets.zero,
            ),
          ),
          ListTile(
            key: const ValueKey('mobile-sync-entry'),
            leading: Icon(AppIcons.cloud_sync_outlined),
            title: Text(l.syncTitle),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(
              context,
              l.syncTitle,
              const SingleChildScrollView(padding: EdgeInsets.all(Space.lg), child: SyncSettings()),
              padding: EdgeInsets.zero,
            ),
          ),
          ListTile(
            leading: Icon(AppIcons.code_rounded),
            title: Text(l.snippets),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(context, l.snippets, const SnippetsPanel()),
          ),
          ListTile(
            leading: Icon(AppIcons.receipt_long_outlined),
            title: Text(l.logs),
            trailing: Icon(AppIcons.chevron_right_rounded),
            onTap: () => _pushTool(context, l.logs, const LogsPanel()),
          ),
        ]),
      ],
    );

    return Column(
      key: const ValueKey('mobile-me-tab'),
      children: [
        _MobileTabHeader(title: l.mobileTabMe),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final twoColumns = constraints.maxWidth >= MobileSize.twoColumnBreakpoint;
              final inset = MobileSize.contentInset(
                constraints.maxWidth,
                maxWidth: twoColumns ? MobileSize.wideContentMaxWidth : MobileSize.contentMaxWidth,
              );
              return ListView(
                padding: EdgeInsets.fromLTRB(inset, Space.md, inset, Space.xl),
                children: [
                  brandCard,
                  const SizedBox(height: Space.md),
                  if (twoColumns)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              backgroundCard,
                              const SizedBox(height: Space.md),
                              terminalSection,
                            ],
                          ),
                        ),
                        const SizedBox(width: Space.lg),
                        Expanded(child: securityAndToolsSection),
                      ],
                    )
                  else ...[
                    backgroundCard,
                    const SizedBox(height: Space.md),
                    terminalSection,
                    const SizedBox(height: Space.md),
                    securityAndToolsSection,
                  ],
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _SettingsGroupCard extends StatelessWidget {
  const _SettingsGroupCard({super.key, required this.child, this.padding = const EdgeInsets.all(Space.md)});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final palette = BrandPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final tokens = StyleTokens.of(context);
    if (tokens.layered) {
      final radius = tokens.glass ? 20.0 : 16.0;
      return RaisedSurface(
        radius: radius,
        child: Material(
          type: MaterialType.transparency,
          borderRadius: BorderRadius.circular(radius - 1),
          clipBehavior: Clip.antiAlias,
          child: Padding(padding: padding, child: child),
        ),
      );
    }
    return Material(
      color: palette.surface.withValues(alpha: .88),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .35)),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

/// Live preview selector for all [InterfaceStyle] choices on mobile Me tab (docs/MOBILE.md §3.1).
class _MobileStylePicker extends StatelessWidget {
  const _MobileStylePicker({required this.selected, required this.onSelect});

  final InterfaceStyle selected;
  final ValueChanged<InterfaceStyle> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final radius = tokens.glassRadius(Radii.card);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.interfaceStyle, style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant)),
        const SizedBox(height: Space.xs),
        Row(
          children: [
            for (final (i, style) in InterfaceStyle.values.indexed) ...[
              if (i > 0) const SizedBox(width: Space.xs),
              Expanded(
                child: Semantics(
                  label: style.label(l),
                  button: true,
                  selected: selected == style,
                  inMutuallyExclusiveGroup: true,
                  child: GestureDetector(
                    key: ValueKey('mobile-style-${style.name}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(style),
                    child: Builder(
                      builder: (context) {
                        final isSelected = selected == style;
                        final inner = Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            StylePreview(style, height: 42),
                            const SizedBox(height: Space.xs),
                            Text(
                              style.label(l),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: isSelected ? scheme.primary : scheme.onSurface,
                                fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                              ),
                            ),
                          ],
                        );
                        final accentRing = BoxDecoration(
                          borderRadius: BorderRadius.circular(radius),
                          border: Border.all(
                            color: isSelected ? scheme.primary : scheme.outlineVariant,
                            width: isSelected ? 2 : 1,
                          ),
                        );
                        if (tokens.layered) {
                          return Container(
                            foregroundDecoration: isSelected ? accentRing : null,
                            child: RaisedSurface(
                              radius: Radii.card,
                              padding: const EdgeInsets.all(Space.xs),
                              child: inner,
                            ),
                          );
                        }
                        return Container(
                          padding: const EdgeInsets.all(Space.xs),
                          decoration: BoxDecoration(
                            color: scheme.surface,
                            borderRadius: BorderRadius.circular(Radii.card),
                          ),
                          foregroundDecoration: accentRing,
                          child: inner,
                        );
                      },
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// Touch-sized switch row using [AppSwitch] so mobile settings match Clear, Cumulus and Dew styles.
class _MobileSwitchRow extends StatelessWidget {
  const _MobileSwitchRow({super.key, required this.title, this.subtitle, required this.value, required this.onChanged});

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = onChanged != null;
    return MergeSemantics(
      child: InkWell(
        onTap: enabled ? () => onChanged!(!value) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: MobileSize.touchTarget),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: theme.textTheme.bodyMedium),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle!,
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: Space.md),
                AppSwitch(value: value, onChanged: onChanged),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Pill chip for mobile quick actions and group filters, adapting to Clear, Cumulus and Dew.
class _MobilePillChip extends StatelessWidget {
  const _MobilePillChip({
    required this.label,
    required this.onTap,
    this.icon,
    this.iconColor,
    this.selected = false,
    this.raised = false,
  });

  final Widget label;
  final VoidCallback onTap;
  final IconData? icon;
  final Color? iconColor;
  final bool selected, raised;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final useRaised = tokens.layered && (selected || raised);
    final content = InkWell(
      borderRadius: BorderRadius.circular(Radii.pill),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[Icon(icon, size: 15, color: iconColor ?? scheme.primary), const SizedBox(width: 6)],
            DefaultTextStyle.merge(
              style: theme.textTheme.labelMedium?.copyWith(
                color: selected ? scheme.primary : scheme.onSurface,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
              child: label,
            ),
          ],
        ),
      ),
    );
    if (useRaised) {
      return RaisedSurface(
        radius: Radii.pill,
        ring: selected && !tokens.glass ? List.filled(2, scheme.primary.withValues(alpha: .35)) : null,
        child: Material(
          type: MaterialType.transparency,
          borderRadius: BorderRadius.circular(Radii.pill),
          clipBehavior: Clip.antiAlias,
          child: content,
        ),
      );
    }
    return Material(
      color: tokens.layered
          ? Colors.transparent
          : selected
          ? scheme.primary.withValues(alpha: .14)
          : scheme.surface,
      shape: StadiumBorder(
        side: BorderSide(
          color: tokens.layered
              ? scheme.onSurface.withValues(alpha: .1)
              : selected
              ? scheme.primary.withValues(alpha: .35)
              : scheme.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }
}

typedef _NavEntry = ({_MobileNavTab tab, IconData icon, IconData selectedIcon, String label, bool badge, int count});

List<_NavEntry> _navEntries(AppLocalizations l, {required bool airyAlert, required bool linkConnected, required int approvals}) =>
    [
      (
        tab: _MobileNavTab.hosts,
        icon: AppIcons.dns_outlined,
        selectedIcon: AppIcons.dns,
        label: l.hosts,
        badge: false,
        count: 0,
      ),
      (
        tab: _MobileNavTab.airy,
        icon: AppIcons.auto_awesome_outlined,
        selectedIcon: AppIcons.auto_awesome_rounded,
        label: l.mobileTabAiry,
        badge: airyAlert,
        count: 0,
      ),
      (
        tab: _MobileNavTab.link,
        icon: AppIcons.phonelink_outlined,
        selectedIcon: AppIcons.phonelink,
        label: l.linkTab,
        badge: approvals > 0 || linkConnected,
        count: approvals,
      ),
      (
        tab: _MobileNavTab.me,
        icon: AppIcons.person_outline_rounded,
        selectedIcon: AppIcons.person_rounded,
        label: l.mobileTabMe,
        badge: false,
        count: 0,
      ),
    ];

/// Styled bottom navigation bar for Cumulus (raised dock) and Dew (floating frosted Liquid Glass dock).
class _MobileLayeredNavBar extends StatelessWidget {
  const _MobileLayeredNavBar({
    super.key,
    required this.selected,
    required this.airyAlert,
    required this.linkConnected,
    required this.approvals,
    required this.onSelect,
  });

  final _MobileNavTab selected;
  final bool airyAlert, linkConnected;
  final int approvals;
  final ValueChanged<_MobileNavTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final tokens = StyleTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    final entries = _navEntries(l, airyAlert: airyAlert, linkConnected: linkConnected, approvals: approvals);

    final row = SizedBox(
      height: tokens.glass ? 58 : 64,
      child: Row(
        children: [
          for (final entry in entries)
            Expanded(
              child: Builder(
                builder: (context) {
                  final active = selected == entry.tab;
                  final glyph = Badge(
                    isLabelVisible: entry.badge,
                    backgroundColor: entry.count > 0 ? scheme.error : palette.primary,
                    label: entry.count > 0 ? Text('${entry.count}') : null,
                    child: Icon(
                      active ? entry.selectedIcon : entry.icon,
                      size: 21,
                      color: active ? palette.primary : scheme.onSurfaceVariant,
                    ),
                  );
                  final item = Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: 4),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        glyph,
                        const SizedBox(height: 2),
                        Text(
                          entry.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: active ? palette.primary : scheme.onSurfaceVariant,
                            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  );
                  return Semantics(
                    selected: active,
                    button: true,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 3, vertical: tokens.glass ? 3 : 6),
                      child: active
                          ? RaisedSurface(
                              radius: Radii.pill,
                              shadows: tokens.glass ? const [] : null,
                              fill: List.filled(
                                2,
                                tokens.glass
                                    ? palette.primary.withValues(alpha: dark ? .22 : .13)
                                    : Color.alphaBlend(
                                        palette.primary.withValues(alpha: dark ? .18 : .1),
                                        tokens.raisedFill.first,
                                      ),
                              ),
                              ring: List.filled(2, palette.primary.withValues(alpha: dark ? .45 : .32)),
                              child: Material(
                                type: MaterialType.transparency,
                                borderRadius: BorderRadius.circular(Radii.pill),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(onTap: () => onSelect(entry.tab), child: item),
                              ),
                            )
                          : Material(
                              type: MaterialType.transparency,
                              borderRadius: BorderRadius.circular(Radii.pill),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(onTap: () => onSelect(entry.tab), child: item),
                            ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );

    if (tokens.glass) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm),
          child: PopupSurface(
            radius: Radii.panel,
            padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: 2),
            child: row,
          ),
        ),
      );
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.raisedFill.first,
        border: Border(top: BorderSide(color: tokens.raisedRing.first)),
        boxShadow: [BoxShadow(color: tokens.shadowNear, blurRadius: 8, offset: const Offset(0, -2))],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.sm),
          child: row,
        ),
      ),
    );
  }
}

/// Styled navigation rail for wide mobile / landscape screens in Cumulus and Dew.
class _MobileLayeredNavRail extends StatelessWidget {
  const _MobileLayeredNavRail({
    super.key,
    required this.selected,
    required this.airyAlert,
    required this.linkConnected,
    required this.approvals,
    required this.onSelect,
  });

  final _MobileNavTab selected;
  final bool airyAlert, linkConnected;
  final int approvals;
  final ValueChanged<_MobileNavTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final tokens = StyleTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    final entries = _navEntries(l, airyAlert: airyAlert, linkConnected: linkConnected, approvals: approvals);
    final content = SafeArea(
      right: false,
      child: SizedBox(
        width: 76,
        child: Column(
          children: [
            const Padding(
              padding: EdgeInsets.only(top: Space.md, bottom: Space.md),
              child: BrandMark(size: 32),
            ),
            for (final entry in entries)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
                child: Builder(
                  builder: (context) {
                    final active = selected == entry.tab;
                    final radius = tokens.glass ? 16.0 : Radii.card;
                    final glyph = Badge(
                      isLabelVisible: entry.badge,
                      backgroundColor: entry.count > 0 ? scheme.error : palette.primary,
                      label: entry.count > 0 ? Text('${entry.count}') : null,
                      child: Icon(
                        active ? entry.selectedIcon : entry.icon,
                        size: 21,
                        color: active ? palette.primary : scheme.onSurfaceVariant,
                      ),
                    );
                    final child = Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: Space.sm),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          glyph,
                          const SizedBox(height: 3),
                          Text(
                            entry.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: active ? palette.primary : scheme.onSurfaceVariant,
                              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    );
                    return Semantics(
                      selected: active,
                      button: true,
                      child: SizedBox(
                        width: double.infinity,
                        child: active
                            ? RaisedSurface(
                                radius: radius,
                                fill: List.filled(
                                  2,
                                  tokens.glass
                                      ? palette.primary.withValues(alpha: dark ? .22 : .13)
                                      : Color.alphaBlend(
                                          palette.primary.withValues(alpha: dark ? .18 : .1),
                                          tokens.raisedFill.first,
                                        ),
                                ),
                                ring: List.filled(2, palette.primary.withValues(alpha: dark ? .45 : .32)),
                                child: Material(
                                  type: MaterialType.transparency,
                                  borderRadius: BorderRadius.circular(radius),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(onTap: () => onSelect(entry.tab), child: child),
                                ),
                              )
                            : Material(
                                type: MaterialType.transparency,
                                borderRadius: BorderRadius.circular(radius),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(onTap: () => onSelect(entry.tab), child: child),
                              ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
    if (tokens.glass) {
      return ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: ColoredBox(color: tokens.popupFill.first, child: content),
        ),
      );
    }
    return ColoredBox(color: tokens.raisedFill.first, child: content);
  }
}
