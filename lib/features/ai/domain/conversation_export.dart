import 'conversation.dart';

/// Headings in the user's language; the export holds nothing beyond the saved readable projection.
class ConversationExportLabels {
  const ConversationExportLabels({required this.user, required this.assistant, required this.execution});
  final String user, assistant;
  final String Function(String capability, String? state, int? exitCode) execution;
}

/// The saved conversation as Markdown: messages, attachment names and the shared text of each execution card.
String conversationMarkdown(AgentConversationRecord record, ConversationExportLabels labels) {
  final out = StringBuffer('# ${_line(record.title)}\n\n')
    ..writeln('${record.createdAt.toLocal().toIso8601String()} – ${record.updatedAt.toLocal().toIso8601String()}');
  for (final entry in record.entries) {
    out.writeln();
    switch (entry.kind) {
      case ConversationEntryKind.user:
        out
          ..writeln('## ${labels.user}')
          ..writeln()
          ..writeln(entry.text.trimRight());
        for (final attachment in entry.attachments) {
          out.writeln('- 📎 ${_line(attachment.name)}');
        }
      case ConversationEntryKind.assistant:
        out
          ..writeln('## ${labels.assistant}')
          ..writeln()
          ..writeln(entry.text.trimRight());
      case ConversationEntryKind.execution:
        out.writeln('> ${labels.execution(entry.capability ?? '', entry.state, entry.exitCode)}');
        if (entry.purpose case final purpose? when purpose.trim().isNotEmpty) out.writeln('> ${_line(purpose)}');
        if (!entry.retracted && entry.text.trim().isNotEmpty) {
          final fence = entry.text.contains('```') ? '~~~~' : '```';
          out
            ..writeln()
            ..writeln(fence)
            ..writeln(entry.text.trimRight())
            ..writeln(fence);
        }
    }
  }
  return out.toString();
}

String _line(String text) => text.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
