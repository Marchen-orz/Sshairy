import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/controls.dart';
import '../../design/dialog.dart';
import '../../design/form_field.dart';
import '../../design/privacy.dart';
import '../../design/select.dart';
import '../../design/theme.dart';
import '../../features/ai/api.dart';
import '../../features/hosts/api.dart';
import '../../features/settings/api.dart';
import '../../foundation/ids.dart';
import '../../l10n/app_localizations.dart';
import 'adapters/client_icon.dart';
import 'controller.dart';
import 'storage.dart';

class McpSettings extends ConsumerStatefulWidget {
  const McpSettings({super.key});

  @override
  ConsumerState<McpSettings> createState() => _McpSettingsState();
}

class _McpSettingsState extends ConsumerState<McpSettings> {
  final _pending = <McpClient>{};
  final _portController = TextEditingController();
  final _portFocus = FocusNode();
  Timer? _portTimer;
  int? _lastSyncedPort;
  String? _error;

  @override
  void initState() {
    super.initState();
    _portFocus.addListener(_onPortFocusChange);
  }

  @override
  void dispose() {
    _portTimer?.cancel();
    _portFocus
      ..removeListener(_onPortFocusChange)
      ..dispose();
    _portController.dispose();
    super.dispose();
  }

  void _onPortFocusChange() {
    if (_portFocus.hasFocus || !mounted) return;
    _portTimer?.cancel();
    final saved = ref.read(settingsProvider).get(SettingKeys.mcpPort);
    final parsed = _parseValidPort(_portController.text);
    if (parsed == null) {
      _portController.text = '$saved';
      return;
    }
    if (parsed != saved) {
      unawaited(_savePort(ref.read(settingsProvider.notifier), parsed));
    }
  }

  int? _parseValidPort(String text) {
    final value = int.tryParse(text.trim());
    if (value == null || value < SettingKeys.mcpPort.min || value > SettingKeys.mcpPort.max) return null;
    return value;
  }

  void _schedulePortSave(SettingsNotifier write, String text) {
    _portTimer?.cancel();
    final parsed = _parseValidPort(text);
    if (parsed == null || parsed == ref.read(settingsProvider).get(SettingKeys.mcpPort)) return;
    _portTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      final latest = _parseValidPort(_portController.text);
      if (latest != null && latest != ref.read(settingsProvider).get(SettingKeys.mcpPort)) {
        unawaited(_savePort(write, latest));
      }
    });
  }

  // Controls stay as they are while a change runs, so quick settings never flash a disabled state.
  Future<void> _change(FutureOr<void> Function() action) async {
    if (_error != null) setState(() => _error = null);
    try {
      await action();
    } on Object {
      if (mounted) setState(() => _error = AppLocalizations.of(context).mcpChangeFailed);
    }
  }

  Future<void> _scope() => showAppDialog<void>(
    context: context,
    builder: (context) => Consumer(
      builder: (context, ref, _) {
        final l = AppLocalizations.of(context);
        final controller = ref.watch(mcpControllerProvider);
        final hosts = ref.watch(settingsProvider).get(SettingKeys.mcpHosts);
        final digests = ref.watch(mcpRouteDigestsProvider);
        final write = ref.read(settingsProvider.notifier);
        return ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final routes = controller.routes();
            final saved = ref.watch(hostsProvider).where((host) => !host.transient).toList();
            final selectable = saved.where((host) => digests.containsKey(host.id)).toList();
            final hasLocal = digests.containsKey(localAgentHostId);
            final allSelectableIds = <HostId>[
              if (hasLocal) localAgentHostId,
              for (final host in selectable) host.id,
            ];
            final localTitle = l.mcpLocalHost(Platform.localHostname);
            return AppDialog(
              title: Text(l.mcpModeAuto),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppToggleRow(
                      title: l.selectAll,
                      checkbox: true,
                      value:
                          allSelectableIds.isNotEmpty &&
                          allSelectableIds.every((id) => hosts[id.value] == digests[id]),
                      onChanged: allSelectableIds.isEmpty && hosts.isEmpty
                          ? null
                          : (value) => _change(
                              () => write.set(SettingKeys.mcpHosts, {
                                if (value)
                                  for (final id in allSelectableIds) id.value: digests[id]!,
                              }),
                            ),
                    ),
                    const Divider(height: Space.sm),
                    if (hasLocal || hosts.containsKey(localAgentHostId.value))
                      AppToggleRow(
                        title: hosts.containsKey(localAgentHostId.value) &&
                                !controller.inAutomaticScope(localAgentHostId, routes)
                            ? l.mcpScopeChanged(localTitle)
                            : localTitle,
                        checkbox: true,
                        value: hosts.containsKey(localAgentHostId.value),
                        onChanged: !hosts.containsKey(localAgentHostId.value) && !hasLocal
                            ? null
                            : (value) => _change(() {
                                final next = {...hosts};
                                if (value) {
                                  next[localAgentHostId.value] = digests[localAgentHostId]!;
                                } else {
                                  next.remove(localAgentHostId.value);
                                }
                                return write.set(SettingKeys.mcpHosts, next);
                              }),
                      ),
                    for (final host in saved)
                      AppToggleRow(
                        title: hosts.containsKey(host.id.value) && !controller.inAutomaticScope(host.id, routes)
                            ? l.mcpScopeChanged(host.title)
                            : host.title,
                        checkbox: true,
                        value: hosts.containsKey(host.id.value),
                        onChanged: !hosts.containsKey(host.id.value) && !digests.containsKey(host.id)
                            ? null
                            : (value) => _change(() {
                                final next = {...hosts};
                                if (value) {
                                  next[host.id.value] = digests[host.id]!;
                                } else {
                                  next.remove(host.id.value);
                                }
                                return write.set(SettingKeys.mcpHosts, next);
                              }),
                      ),
                  ],
                ),
              ),
              actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(l.close))],
            );
          },
        );
      },
    ),
  );

  Future<void> _audit(McpController controller) async {
    final operations = mcpAuditOperations(await controller.audit.recent());
    if (!mounted) return;
    final l = AppLocalizations.of(context);
    final names = {
      localAgentHostId.value: l.mcpLocalHost(Platform.localHostname),
      for (final host in ref.read(hostsProvider)) host.id.value: host.title,
    };
    await showAppDialog<void>(
      context: context,
      builder: (context) {
        final l = AppLocalizations.of(context);
        return AppDialog(
          title: Text(l.mcpAudit),
          width: 600,
          content: operations.isEmpty
              ? Text(l.mcpAuditEmpty)
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final record in operations) _auditRow(context, l, record, names)],
                  ),
                ),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(l.close))],
        );
      },
    );
  }

  Widget _auditRow(BuildContext context, AppLocalizations l, Map<String, Object?> record, Map<String, String> names) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final outcome = '${record['outcome']}';
    final finished = record['stage'] == 'finished' || record['stage'] == 'withheld';
    final (icon, color, status) = switch (outcome) {
      _ when !finished => (AppIcons.schedule_rounded, scheme.onSurfaceVariant, l.mcpAuditRunning),
      'completed' => (AppIcons.check_circle_outline_rounded, scheme.primary, l.mcpAuditCompleted),
      'cancelled' => (AppIcons.remove_circle_outline_rounded, scheme.onSurfaceVariant, l.mcpAuditCancelled),
      'hostDenied' => (AppIcons.block_rounded, scheme.error, l.mcpAuditHostDenied),
      'reviewDenied' => (AppIcons.block_rounded, scheme.error, l.mcpAuditReviewDenied),
      'reviewUnavailable' => (AppIcons.error_outline_rounded, scheme.error, l.mcpAuditReviewUnavailable),
      'outsideScope' => (AppIcons.block_rounded, scheme.error, l.mcpAuditOutsideScope),
      'scopeChanged' => (AppIcons.error_outline_rounded, scheme.error, l.mcpAuditScopeChanged),
      'notExposed' => (AppIcons.block_rounded, scheme.error, l.mcpAuditNotExposed),
      'invalidArgument' => (AppIcons.error_outline_rounded, scheme.error, l.mcpAuditInvalid),
      _ => (AppIcons.error_outline_rounded, scheme.error, l.mcpAuditFailed(outcome)),
    };
    final tool = switch (record['tool']) {
      'host_list' => l.aiAgentToolHosts,
      'terminal_list' => l.aiAgentToolTerminals,
      'terminal_history_read' => l.aiAgentToolTerminalHistory,
      'terminal_screen_read' => l.aiAgentToolTerminalScreen,
      'diagnostics_collect' => switch (record['template']) {
        'systemSummary' => l.aiAgentDiagnosticSystem,
        'storageCapacity' => l.aiAgentDiagnosticStorage,
        'processSummary' => l.aiAgentDiagnosticProcesses,
        'listeningPorts' => l.aiAgentDiagnosticPorts,
        'serviceStates' => l.aiAgentDiagnosticServices,
        _ => l.aiAgentDiagnostics,
      },
      final String name when agentTools.any((tool) => tool.name == name) => name,
      _ => l.mcpAuditNotExposed,
    };
    final client = McpClient.values.asNameMap()[record['client']]?.label ?? '${record['client']}';
    final host = record['host'] is String ? names[record['host']] ?? '${record['host']}' : null;
    final mode = switch (record['mode']) {
      'model' => l.mcpModeModel,
      'automatic' => l.mcpModeAuto,
      _ => l.mcpModeHost,
    };
    final time = DateTime.tryParse('${record['time']}')?.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    final now = DateTime.now();
    final stamp = time == null
        ? ''
        : time.year == now.year && time.month == now.month && time.day == now.day
        ? '${two(time.hour)}:${two(time.minute)}:${two(time.second)}'
        : '${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Space.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 16, color: color),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(host == null ? tool : '$tool · $host'),
                Text([client, mode, status].join(' · '), style: muted),
              ],
            ),
          ),
          const SizedBox(width: Space.md),
          Text(stamp, style: muted?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final settings = ref.watch(settingsProvider);
    final write = ref.read(settingsProvider.notifier);
    final controller = ref.watch(mcpControllerProvider);
    final enabled = settings.get(SettingKeys.mcpEnabled);
    final mode = settings.get(SettingKeys.mcpMode);
    final hosts = settings.get(SettingKeys.mcpHosts);
    final scopedIds = mode == McpApprovalMode.automatic
        ? <HostId>[
            if (hosts.containsKey(localAgentHostId.value)) localAgentHostId,
            for (final host in ref.watch(hostsProvider))
              if (!host.transient && hosts.containsKey(host.id.value)) host.id,
          ]
        : const <HostId>[];
    final port = settings.get(SettingKeys.mcpPort);
    final idleTimeout = settings.get(SettingKeys.mcpIdleTimeout);
    if (_lastSyncedPort != port && !_portFocus.hasFocus) {
      _lastSyncedPort = port;
      _portController.text = '$port';
    }
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppToggleRow(
            title: 'MCP',
            // The address keeps its line whether or not the listener is up, so toggling never shifts the layout.
            subtitle: controller.failed ? l.mcpStartFailed : controller.url,
            value: enabled,
            onChanged: (value) => _change(() => write.set(SettingKeys.mcpEnabled, value)),
          ),
          const SizedBox(height: Space.md),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: Space.md,
                  runSpacing: Space.sm,
                  children: [
                    SizedBox(
                      width: 112,
                      child: AppFormField(
                        label: l.port,
                        child: TextFormField(
                          controller: _portController,
                          focusNode: _portFocus,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                            LengthLimitingTextInputFormatter(5),
                          ],
                          decoration: AppFormField.decoration(context),
                          onChanged: (text) => _schedulePortSave(write, text),
                          onFieldSubmitted: (text) {
                            _portTimer?.cancel();
                            final parsed = _parseValidPort(text);
                            if (parsed != null && parsed != port) unawaited(_savePort(write, parsed));
                          },
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 160,
                      child: Tooltip(
                        message: l.mcpIdleTimeoutHint,
                        child: AppSelect<McpIdleTimeout>(
                          label: l.mcpIdleTimeout,
                          value: idleTimeout,
                          options: [
                            for (final timeout in McpIdleTimeout.values)
                              AppOption(timeout, l.mcpIdleHours(timeout.hours)),
                          ],
                          onChanged: (value) => _change(() => write.set(SettingKeys.mcpIdleTimeout, value)),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final options = {
                      McpApprovalMode.model: l.mcpModeModel,
                      McpApprovalMode.host: l.mcpModeHost,
                      McpApprovalMode.automatic: l.mcpModeAuto,
                    };
                    void select(McpApprovalMode value) => _change(() => write.set(SettingKeys.mcpMode, value));
                    final routes = scopedIds.isEmpty ? const <HostId, String>{} : controller.routes();
                    final changed = scopedIds.any((id) => !controller.inAutomaticScope(id, routes));
                    return Wrap(
                      spacing: Space.sm,
                      runSpacing: Space.sm,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (constraints.maxWidth < WorkspaceSize.toolPanel)
                          AppSelect<McpApprovalMode>(
                            value: mode,
                            options: [for (final entry in options.entries) AppOption(entry.key, entry.value)],
                            onChanged: select,
                          )
                        else
                          AppSegmented<McpApprovalMode>(
                            segments: options,
                            tooltips: {
                              McpApprovalMode.model: l.mcpModeModelHint,
                              McpApprovalMode.host: l.mcpModeHostHint,
                              McpApprovalMode.automatic: l.mcpModeAutoHint,
                            },
                            selected: mode,
                            onChanged: select,
                          ),
                        if (mode == McpApprovalMode.automatic)
                          TextButton.icon(
                            onPressed: _scope,
                            style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: Space.sm)),
                            icon: Icon(
                              changed ? AppIcons.error_outline_rounded : AppIcons.dns_outlined,
                              size: 16,
                              color: changed ? theme.colorScheme.error : null,
                            ),
                            label: Text(l.mcpScopeHosts(scopedIds.length)),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: Space.lg),
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [for (final client in McpClient.values) _client(controller, client, l)],
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.sm),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => _change(() => _audit(controller)),
              style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: Space.xs)),
              icon: Icon(AppIcons.history_rounded, size: 16),
              label: Text(l.mcpAudit),
            ),
          ),
          if (_error != null) Text(_error!, style: muted?.copyWith(color: theme.colorScheme.error)),
        ],
      ),
    );
  }

  Future<void> _savePort(SettingsNotifier write, int port) => _change(() async {
    await write.set(SettingKeys.mcpPort, port);
    _lastSyncedPort = port;
  });

  Widget _client(McpController controller, McpClient client, AppLocalizations l) {
    final state = controller.clients.status(client);
    final on = controller.paired(client);
    final blocked = state == SkillStatus.conflict || state == SkillStatus.unavailable;
    final problem = switch (state) {
      SkillStatus.conflict => l.mcpClientConflict,
      SkillStatus.unavailable => l.mcpClientUnavailable,
      SkillStatus.absent when on => l.mcpClientUnavailable,
      _ when controller.clientUpdateFailed(client) => l.mcpChangeFailed,
      _ => null,
    };
    return AppIconToggle(
      icon: McpClientIcon(client),
      tooltip: problem == null ? client.label : '${client.label}\n$problem',
      alert: problem != null,
      value: on,
      onChanged: !on && (blocked || !controller.running)
          ? null
          : (value) {
              if (!_pending.add(client)) return;
              _change(() => value ? controller.connect(client) : controller.disconnect(client))
                  .whenComplete(() => _pending.remove(client));
            },
    );
  }
}

class McpPrompts extends ConsumerStatefulWidget {
  const McpPrompts({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<McpPrompts> createState() => _McpPromptsState();
}

class _McpPromptsState extends ConsumerState<McpPrompts> {
  McpApproval? _shown;

  Future<void> _show(McpController controller, McpApproval approval) async {
    if (!mounted || !identical(controller.approval, approval)) {
      _shown = null;
      if (mounted) setState(() {});
      return;
    }
    BuildContext? routeContext;
    final dialog = showAppDialog<bool>(
      context: context,
      builder: (context) {
        routeContext = context;
        if (!mounted || !identical(controller.approval, approval)) {
          final route = ModalRoute.of(context);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (route != null && route.isActive) route.navigator?.removeRoute(route, false);
          });
          return const SizedBox.shrink();
        }
        final l = AppLocalizations.of(context);
        final (title, message) = switch (approval) {
          McpConnectionApproval() => (l.mcpConnectionTitle, l.mcpConnectionPrompt(approval.client.label)),
          McpHostApproval() => (l.aiAgentHostAccessTitle, _hostPrompt(l, approval)),
          McpTerminalApproval(:final terminal, :final maxLines) => (
            maxLines == null ? l.aiAgentToolTerminalHistory : l.aiAgentToolTerminalScreen,
            maxLines == null
                ? l.mcpTerminalHistoryPrompt(approval.client.label, terminal.label)
                : l.mcpTerminalScreenPrompt(approval.client.label, terminal.label, maxLines),
          ),
          McpWorkspaceApproval(:final capability, :final windows) => (
            _workspaceAction(l, capability),
            l.mcpWorkspacePrompt(approval.client.label, windows.join('\n')),
          ),
          McpLocalApproval(:final purpose, :final directory, :final write) => (
            l.aiAgentLocalAccessTitle,
            [
              l.mcpLocalPrompt(approval.client.label),
              if (write)
                l.aiAgentLocalAccessWrite
              else if (directory)
                l.aiAgentLocalAccessFolder
              else
                l.aiAgentLocalAccessFile,
              if (purpose.isNotEmpty) purpose,
            ].join('\n'),
          ),
        };
        final path = approval is McpLocalApproval ? approval.path : null;
        return AppDialog(
          title: Text(title),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (path != null) ...[
                  PrivacyRevealText(
                    path,
                    selectable: true,
                    style: mono(context, Theme.of(context).textTheme.bodyMedium),
                    eyeButtonKey: const ValueKey('mcp-local-access-reveal'),
                  ),
                  const SizedBox(height: Space.sm),
                ],
                PrivacyRevealText(message, eyeButtonKey: const ValueKey('mcp-approval-reveal')),
              ],
            ),
          ),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(switch (approval) {
                McpLocalApproval(directory: true) when path == null => l.aiAgentLocalAccessChooseFolder,
                McpLocalApproval() when path == null => l.aiAgentLocalAccessChooseFile,
                _ => l.aiAgentHostAccessAllow,
              }),
            ),
          ],
        );
      },
    );
    void changed() {
      if (identical(controller.approval, approval)) return;
      final dialogContext = routeContext;
      if (dialogContext == null || !dialogContext.mounted) return;
      final route = ModalRoute.of(dialogContext);
      if (route != null && route.isActive) route.navigator?.removeRoute(route, false);
    }

    controller.addListener(changed);
    try {
      final allowed = await dialog ?? false;
      if (approval is McpLocalApproval && allowed && mounted && identical(controller.approval, approval)) {
        String? path;
        try {
          path = approval.path ?? await chooseLocalGrantPath(directory: approval.directory);
        } on Object {
          path = null;
        }
        controller.decideLocal(approval, mounted ? path : null);
      } else {
        controller.decide(approval, allowed && mounted);
      }
    } finally {
      controller.removeListener(changed);
      if (mounted) setState(() => _shown = null);
    }
  }

  String _workspaceAction(AppLocalizations l, String id) => switch (id) {
    'session.close' => l.aiAgentToolSessionClose,
    'session.reconnect' => l.aiAgentToolSessionReconnect,
    'workspace.focus' => l.aiAgentToolWorkspaceFocus,
    'workspace.split' => l.aiAgentToolWorkspaceSplit,
    'workspace.renameTab' => l.aiAgentToolWorkspaceRename,
    'workspace.closeTabs' => l.aiAgentToolWorkspaceCloseTabs,
    _ => l.aiAgentHostAccessTitle,
  };

  String _hostPrompt(AppLocalizations l, McpHostApproval approval) {
    if (approval.host.id == localAgentHostId) {
      return l.mcpHostPrompt(approval.client.label, l.mcpLocalHost(Platform.localHostname));
    }
    final saved = ref.read(hostsProvider).where((host) => host.id == approval.host.id).firstOrNull;
    final target = saved == null
        ? approval.host.id.value
        : saved.label.isEmpty
        ? saved.target
        : '${saved.label} (${saved.target})';
    return l.mcpHostPrompt(approval.client.label, target);
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(mcpControllerProvider);
    return ListenableBuilder(
      listenable: controller,
      child: widget.child,
      builder: (context, child) {
        final approval = controller.approval;
        if (_shown == null && approval != null) {
          _shown = approval;
          WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_show(controller, approval)));
        }
        return child!;
      },
    );
  }
}
