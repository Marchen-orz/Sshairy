import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../design/dialog.dart';
import '../design/floating_window.dart';
import '../design/theme.dart';
import '../features/ai/api.dart';
import '../features/connections/api.dart';
import '../features/credentials/api.dart';
import '../features/files/api.dart';
import '../features/forwarding/api.dart';
import '../features/hosts/api.dart';
import '../features/settings/api.dart';
import '../features/snippets/api.dart';
import '../features/terminal/api.dart';
import '../features/workspace/api.dart';
import '../foundation/audit_log.dart';
import '../foundation/diagnostics.dart';
import '../l10n/app_localizations.dart';
import '../platform/desktop_window.dart';
import 'mcp/controller.dart';

enum _ExitFailureChoice { back, retry, quit }

/// Every close request shares this decision and drain sequence, including the custom titlebar and Alt+F4.
class ShutdownGuard extends ConsumerStatefulWidget {
  const ShutdownGuard({super.key, required this.child, this.window});
  final Widget child;
  final DesktopWindow? window;

  @override
  ConsumerState<ShutdownGuard> createState() => _ShutdownGuardState();
}

class _ShutdownGuardState extends ConsumerState<ShutdownGuard> {
  late final _listener = AppLifecycleListener(onExitRequested: _onExit);
  var _asking = false;
  var _draining = false;

  DesktopWindow get _window => widget.window ?? DesktopWindow.instance;

  @override
  void initState() {
    super.initState();
    _listener;
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  Future<AppExitResponse> _onExit() async {
    if (_asking) return AppExitResponse.cancel;
    _asking = true;
    final transfers = ref.read(transfersProvider.notifier);
    final edits = ref.read(editsProvider.notifier);
    final forwards = ref.read(forwardsProvider.notifier);
    try {
      // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
      final agent = ref.exists(agentRuntimeProvider) ? ref.read(agentRuntimeProvider) : null;
      // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
      final mcp = ref.exists(mcpControllerProvider) ? ref.read(mcpControllerProvider) : null;
      final running = transfers.activeCount;
      final unsaved = edits.unsavedCount;
      final tunnels = ref.read(forwardsProvider).where((f) => f.active).length;
      final sessions = ref
          .read(terminalSessionsProvider)
          .values
          .where((s) => s.status == SessionStatus.connected || s.status == SessionStatus.connecting)
          .length;
      final agentBusy = agent?.busy ?? false;
      var confirmedByCloseDialog = false;
      if (!_window.isDirectQuit && _window.supportsTray && _window.value.supported) {
        final action = ref.read(settingsProvider).get(SettingKeys.closeAction);
        if (action == CloseAction.tray) {
          await _hideToTray();
          return AppExitResponse.cancel;
        }
        if (action == CloseAction.ask) {
          final decision = await _chooseCloseAction(running, unsaved, tunnels, sessions, agentBusy);
          if (decision == null) return AppExitResponse.cancel;
          if (decision.remember) {
            await ref.read(settingsProvider.notifier).set(SettingKeys.closeAction, decision.action);
          }
          if (decision.action == CloseAction.tray) {
            await _hideToTray();
            return AppExitResponse.cancel;
          }
          confirmedByCloseDialog = true;
        }
      }
      if (!await confirmCloseFloatingWindows()) return AppExitResponse.cancel;
      // Work that would be lost always asks; otherwise the confirmQuit setting decides.
      final ask =
          !confirmedByCloseDialog &&
          (running > 0 ||
              unsaved > 0 ||
              tunnels > 0 ||
              agentBusy ||
              ref.read(settingsProvider).get(SettingKeys.confirmQuit));
      if (ask && !await _confirm(running, unsaved, tunnels, sessions, agentBusy)) {
        return AppExitResponse.cancel;
      }
      while (mounted) {
        setState(() => _draining = true);
        // Cleanup and engine teardown happen after the window is gone, never on a frozen frame.
        await _window.hide();
        try {
          await Future.wait([
            transfers.shutdown(),
            edits.shutdown(),
            forwards.shutdown(),
            if (agent != null) agent.shutdown(),
            if (mcp != null) mcp.shutdown(),
            // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
            if (ref.exists(aiTerminalServiceProvider)) ref.read(aiTerminalServiceProvider).shutdown(),
          ]).timeout(const Duration(seconds: 8));
          await Future.wait([
            ref.read(hostsProvider.notifier).saved,
            ref.read(keysProvider.notifier).saved,
            ref.read(hostTrustProvider).saved,
            ref.read(settingsProvider.notifier).saved,
            ref.read(snippetsProvider.notifier).saved,
            ref.read(localProfilesProvider.notifier).saved,
            ref.read(workspaceProvider.notifier).saved,
            // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
            if (ref.exists(folderSyncsProvider)) ref.read(folderSyncsProvider.notifier).saved,
            // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
            if (ref.exists(aiConfigurationProvider)) ref.read(aiConfigurationProvider.notifier).saved,
            // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
            if (ref.exists(aiJournalProvider)) ref.read(aiJournalProvider).saved,
            // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
            if (ref.exists(agentConversationsProvider)) ref.read(agentConversationsProvider).flush(),
          ]).timeout(const Duration(seconds: 5));
          await ref.read(terminalSessionsProvider.notifier).shutdown().timeout(const Duration(seconds: 5));
          ref.read(connectionManagerProvider).closeAll();
          await _closeDiagnostics();
          await _window.relaunchIfRequested();
          return AppExitResponse.exit;
        } on Object {
          ref
              .read(diagnosticLogProvider)
              .record(DiagnosticArea.application, DiagnosticAction.shutdown, DiagnosticOutcome.failed);
          if (!mounted) return AppExitResponse.cancel;
          setState(() => _draining = false);
          await _window.show();
          if (!mounted) return AppExitResponse.cancel;
          switch (await _failure()) {
            case _ExitFailureChoice.retry:
              continue;
            case _ExitFailureChoice.quit:
              // Only an explicit choice can abandon pending saves or an unconfirmed remote listener.
              await _window.hide();
              ref.read(terminalSessionsProvider.notifier).closeAll();
              ref.read(connectionManagerProvider).closeAll();
              await _window.relaunchIfRequested();
              return AppExitResponse.exit;
            case _ExitFailureChoice.back:
              transfers.resumeAfterShutdown();
              edits.resumeAfterShutdown();
              forwards.resumeAfterShutdown();
              mcp?.resume();
              return AppExitResponse.cancel;
          }
        }
      }
      return AppExitResponse.cancel;
    } finally {
      _asking = false;
      if (mounted) setState(() => _draining = false);
    }
  }

  Future<void> _closeDiagnostics() async {
    final log = ref.read(diagnosticLogProvider);
    log.record(DiagnosticArea.application, DiagnosticAction.shutdown, DiagnosticOutcome.succeeded);
    // A diagnostic IO failure must not turn a successful business drain into a failed save.
    try {
      await Future.wait([log.close(), ref.read(auditLogProvider).close()]).timeout(const Duration(seconds: 1));
    } on Object {
      return;
    }
  }

  Future<bool> _hideToTray() async {
    if (!mounted) return false;
    final l = AppLocalizations.of(context);
    return _window.hideToTray(showLabel: l.trayShow, quitLabel: l.quit);
  }

  List<String> _activityLines(
    AppLocalizations l,
    int running,
    int unsaved,
    int tunnels,
    int sessions,
    bool agentBusy,
  ) => [
    if (agentBusy) l.aiAgentTitle,
    if (sessions > 0) l.sessionsOpen(sessions),
    if (running > 0) l.transfersRunning(running),
    if (unsaved > 0) l.editsUnsaved(unsaved),
    if (tunnels > 0) l.forwardsRunning(tunnels),
    if (running > 0 || unsaved > 0) l.quitNote,
  ];

  Future<({CloseAction action, bool remember})?> _chooseCloseAction(
    int running,
    int unsaved,
    int tunnels,
    int sessions,
    bool agentBusy,
  ) async {
    if (!mounted) return null;
    final l = AppLocalizations.of(context);
    final lines = _activityLines(l, running, unsaved, tunnels, sessions, agentBusy);
    return showAppDialog<({CloseAction action, bool remember})>(
      context: context,
      builder: (_) => _CloseActionDialog(lines: lines),
    );
  }

  Future<bool> _confirm(int running, int unsaved, int tunnels, int sessions, bool agentBusy) async {
    if (!mounted) return false;
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final lines = _activityLines(l, running, unsaved, tunnels, sessions, agentBusy);
    return await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            title: Text(l.quitTitle),
            content: lines.isEmpty ? null : Text(lines.join('\n')),
            actions: [
              TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.quit),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<_ExitFailureChoice> _failure() async {
    final l = AppLocalizations.of(context);
    return await showAppDialog<_ExitFailureChoice>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AppDialog(
            content: Text(l.quitFailed),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.pop(context, _ExitFailureChoice.back),
                child: Text(l.returnToApp),
              ),
              TextButton(onPressed: () => Navigator.pop(context, _ExitFailureChoice.retry), child: Text(l.retryAction)),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                onPressed: () => Navigator.pop(context, _ExitFailureChoice.quit),
                child: Text(l.quitAnyway),
              ),
            ],
          ),
        ) ??
        _ExitFailureChoice.back;
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      widget.child,
      if (_draining) ...[
        ModalBarrier(dismissible: false, color: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.2)),
        const Center(child: CircularProgressIndicator()),
      ],
    ],
  );
}

class _CloseActionDialog extends StatefulWidget {
  const _CloseActionDialog({required this.lines});

  final List<String> lines;

  @override
  State<_CloseActionDialog> createState() => _CloseActionDialogState();
}

class _CloseActionDialogState extends State<_CloseActionDialog> {
  var _remember = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AppDialog(
      width: 500,
      title: Text(l.closeTitle),
      content: widget.lines.isEmpty ? null : Text(widget.lines.join('\n')),
      leadingAction: InkWell(
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: () => setState(() => _remember = !_remember),
        child: Padding(
          padding: const EdgeInsets.only(right: Space.xs),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                value: _remember,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                onChanged: (value) => setState(() => _remember = value ?? false),
              ),
              const SizedBox(width: Space.xs),
              Text(l.closeDontAsk, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(autofocus: true, onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        TextButton(
          onPressed: () => Navigator.pop(context, (action: CloseAction.tray, remember: _remember)),
          child: Text(l.closeActionTray),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: theme.colorScheme.error),
          onPressed: () => Navigator.pop(context, (action: CloseAction.quit, remember: _remember)),
          child: Text(l.quit),
        ),
      ],
    );
  }
}
