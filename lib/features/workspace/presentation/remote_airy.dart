import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../ai/api.dart';
import '../../link/api.dart';

/// The paired computer's Airy Agent, shaped like a local one so the same conversation list can draw it.
class RemoteAgentMirror extends ChangeNotifier implements AgentConversationView {
  RemoteAgentMirror(this._link) {
    _link.addListener(_sync);
    _sync();
  }

  final LinkClientController _link;
  final _entries = <AgentTimelineEntry>[];
  AgentApproval? _approval;
  String? _approvalId;
  var _busy = false, _reviewing = false;
  int? _paused;

  @override
  List<AgentTimelineEntry> get timeline => List.unmodifiable(_entries);
  @override
  bool get busy => _busy;
  @override
  bool get reviewing => _reviewing;
  @override
  AgentApproval? get approval => _approval;
  @override
  int? get pausedAfter => _paused;

  void _sync() {
    final snapshot = _link.remoteAgent;
    _busy = snapshot.busy;
    _reviewing = snapshot.reviewing;
    _paused = snapshot.pausedAfter;
    // Earlier objects are reused so rows already on screen keep their identity, scroll and animation state.
    final entries = snapshot.entries;
    for (final (index, entry) in entries.indexed) {
      final existing = index < _entries.length ? _entries[index] : null;
      if (entry.kind == 'exec') {
        final run = existing is AgentExecution && existing.id == entry.id
            ? existing
            : AgentExecution(entry.id, entry.capability, entry.target, entry.command, '');
        run
          ..purpose = entry.text
          ..state = entry.state.isEmpty ? 'pending' : entry.state
          ..failure = entry.failure
          ..exitCode = entry.exitCode;
        _place(index, run);
      } else {
        final role = entry.kind == 'user' ? 'user' : 'assistant';
        final chat = existing is AgentChatEntry && existing.role == role ? existing : AgentChatEntry(role, '');
        chat.text = entry.text;
        _place(index, chat);
      }
    }
    if (_entries.length > entries.length) _entries.removeRange(entries.length, _entries.length);

    final pending = _link.pendingApprovals.where((item) => item.source == LinkApprovalSource.agentAction).firstOrNull;
    if (pending == null) {
      _approval = null;
      _approvalId = null;
    } else if (pending.approvalId != _approvalId) {
      _approvalId = pending.approvalId;
      _approval = AgentApproval(pending.target, pending.command, pending.cwd, 'agent.execute', purpose: pending.title);
    }
    notifyListeners();
  }

  void _place(int index, AgentTimelineEntry entry) {
    if (index < _entries.length) {
      _entries[index] = entry;
    } else {
      _entries.add(entry);
    }
  }

  @override
  void approve(bool allowed, {required AgentApproval expected, bool remember = false}) {
    final id = _approvalId;
    if (id != null && identical(expected, _approval)) unawaited(_link.decideApproval(id, allowed));
  }

  @override
  void resume() => unawaited(_link.agentResume());

  @override
  void dispose() {
    _link.removeListener(_sync);
    super.dispose();
  }
}

/// Airy tab content while a computer is connected: its Agent in the same layout as this phone's own.
class RemoteAiryPanel extends ConsumerStatefulWidget {
  const RemoteAiryPanel({super.key});

  @override
  ConsumerState<RemoteAiryPanel> createState() => _RemoteAiryPanelState();
}

class _RemoteAiryPanelState extends ConsumerState<RemoteAiryPanel> {
  late final LinkClientController _link = ref.read(linkClientControllerProvider);
  late final RemoteAgentMirror _mirror = RemoteAgentMirror(_link);

  @override
  void initState() {
    super.initState();
    unawaited(_link.setAgentWatch(true));
  }

  @override
  void dispose() {
    unawaited(_link.setAgentWatch(false));
    _mirror.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: _link,
      builder: (context, _) {
        if (!_link.connected) return const SizedBox.shrink();
        if (!_link.agentAttached) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l.remoteAgentDenied, textAlign: TextAlign.center),
                const SizedBox(height: Space.md),
                OutlinedButton(onPressed: () => unawaited(_link.setAgentWatch(true)), child: Text(l.retryAction)),
              ],
            ),
          );
        }
        final snapshot = _link.remoteAgent;
        final binding = snapshot.binding;
        return RemoteAgentPanel(
          view: _mirror,
          listenable: _mirror,
          enabled: snapshot.configured,
          target: snapshot.host,
          model: snapshot.model,
          binding: binding,
          loadModels: snapshot.model.isEmpty ? null : (cancel) => _link.agentModels(binding, cancel),
          onModelChanged: binding.isEmpty ? null : (model) => unawaited(_link.agentSelectModel(binding, model)),
          mode: AgentPermissionMode.values.where((mode) => mode.name == snapshot.mode).firstOrNull,
          onModeChanged: binding.isEmpty || !snapshot.canChangeMode
              ? null
              : (mode) => unawaited(_link.agentSelectMode(binding, mode.name)),
          contextUsedTokens: snapshot.contextUsedTokens,
          contextWindow: snapshot.contextWindow,
          contextReported: snapshot.contextReported,
          error: snapshot.error,
          onSend: (text) => unawaited(_link.agentSend(text)),
          onStop: () => unawaited(_link.agentStop()),
        );
      },
    );
  }
}
