import 'runtime.dart';

/// What the conversation list needs from a running Agent: the local runtime, or a paired computer's mirror.
abstract interface class AgentConversationView {
  List<AgentTimelineEntry> get timeline;
  bool get busy;
  bool get reviewing;
  AgentApproval? get approval;
  int? get pausedAfter;
  void approve(bool allowed, {required AgentApproval expected, bool remember = false});
  void resume();
}
