import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../application/link_service.dart';
import '../domain/protocol.dart';

/// The desktop Airy Agent as seen from a paired phone: its timeline, with send, stop and continue.
class RemoteAgentView extends ConsumerStatefulWidget {
  const RemoteAgentView({super.key});

  @override
  ConsumerState<RemoteAgentView> createState() => _RemoteAgentViewState();
}

class _RemoteAgentViewState extends ConsumerState<RemoteAgentView> {
  final _goal = TextEditingController();
  final _scroll = ScrollController();
  late final LinkClientController _link = ref.read(linkClientControllerProvider);
  var _entries = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_link.setAgentWatch(true));
  }

  @override
  void dispose() {
    unawaited(_link.setAgentWatch(false));
    _goal.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _send() {
    final text = _goal.text.trim();
    if (text.isEmpty) return;
    _goal.clear();
    unawaited(_link.agentSend(text));
  }

  void _follow(int count) {
    if (count == _entries) return;
    _entries = count;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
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
        final agent = _link.remoteAgent;
        _follow(agent.entries.length);
        final paused = agent.phase == 'awaitingContinue';
        return Column(
          children: [
            if (agent.busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: agent.configured
                  ? ListView.separated(
                      controller: _scroll,
                      padding: const EdgeInsets.all(Space.lg),
                      itemCount: agent.entries.length,
                      separatorBuilder: (_, _) => const SizedBox(height: Space.md),
                      itemBuilder: (_, index) => _Entry(agent.entries[index]),
                    )
                  : Center(child: Text(l.aiAgentConfigure, textAlign: TextAlign.center)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.sm, Space.sm),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _goal,
                      enabled: agent.configured && !agent.busy,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(hintText: l.aiAgentGoal, isDense: true),
                    ),
                  ),
                  if (paused)
                    IconButton(
                      tooltip: l.aiAgentContinue,
                      icon: Icon(Icons.play_arrow_rounded, color: scheme.primary),
                      onPressed: () => unawaited(_link.agentResume()),
                    ),
                  if (agent.busy)
                    IconButton(
                      tooltip: l.stop,
                      icon: const Icon(Icons.stop_rounded),
                      onPressed: () => unawaited(_link.agentStop()),
                    )
                  else
                    IconButton(
                      tooltip: l.aiAgentSend,
                      icon: Icon(Icons.send_rounded, color: scheme.primary),
                      onPressed: agent.configured ? _send : null,
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Entry extends StatelessWidget {
  const _Entry(this.entry);

  final LinkAgentEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    switch (entry.kind) {
      case 'user':
        return Align(
          alignment: Alignment.centerRight,
          child: DecoratedBox(
            decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: BorderRadius.circular(Radii.card)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
              child: SelectableText(entry.text, style: TextStyle(color: scheme.onPrimaryContainer)),
            ),
          ),
        );
      case 'exec':
        final failed = const {'failed', 'outcomeUnknown', 'cancelled', 'interrupted'}.contains(entry.state);
        final done = entry.state == 'completed';
        return DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(Radii.control),
          ),
          child: Padding(
            padding: const EdgeInsets.all(Space.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: Space.sm),
                  child: done
                      ? Icon(Icons.check_circle_outline_rounded, size: 16, color: scheme.primary)
                      : failed
                      ? Icon(Icons.error_outline_rounded, size: 16, color: scheme.error)
                      : const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (entry.text.isNotEmpty) Text(entry.text, style: theme.textTheme.bodyMedium),
                      Text(
                        entry.target.isEmpty ? entry.command : '${entry.target}  ${entry.command}',
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: MonoFont.of(context).apply(theme.textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      default:
        return SelectableText(entry.text, style: theme.textTheme.bodyMedium);
    }
  }
}
