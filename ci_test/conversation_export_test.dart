import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/ai/domain/conversation_export.dart';

void main() {
  test('a conversation exports its readable projection as Markdown', () {
    final record = AgentConversationRecord(
      id: 'c1',
      title: 'Disk\nfull',
      createdAt: DateTime.utc(2026, 12, 11, 1),
      updatedAt: DateTime.utc(2026, 12, 11, 2),
      destination: 'https://model.example/v1 secret-destination',
      entries: [
        ConversationEntry(
          kind: ConversationEntryKind.user,
          text: 'why is / full?',
          attachments: [AgentAttachment.text(id: 'a', name: 'web-1 screen', text: 'df output')],
        ),
        const ConversationEntry(
          kind: ConversationEntryKind.execution,
          text: 'Filesystem Use%\n/dev/sda1 98%',
          capability: 'command.execute',
          state: 'completed',
          exitCode: 0,
          purpose: 'check free space',
        ),
        const ConversationEntry(
          kind: ConversationEntryKind.execution,
          text: 'withdrawn output',
          capability: 'command.execute',
          state: 'completed',
          retracted: true,
        ),
        const ConversationEntry(kind: ConversationEntryKind.assistant, text: '/ is 98% used [E1:L2].'),
      ],
    );
    final markdown = conversationMarkdown(
      record,
      ConversationExportLabels(
        user: 'You',
        assistant: 'Airy',
        execution: (capability, state, exitCode) => '$capability · $state · $exitCode',
      ),
    );
    expect(markdown, startsWith('# Disk full\n'));
    expect(markdown, contains('## You\n\nwhy is / full?\n- 📎 web-1 screen'));
    expect(markdown, contains('> command.execute · completed · 0\n> check free space\n\n```\nFilesystem Use%'));
    expect(markdown, contains('## Airy\n\n/ is 98% used [E1:L2].'));
    expect(markdown, isNot(contains('withdrawn output')));
    expect(markdown, isNot(contains('df output')));
    expect(markdown, isNot(contains('secret-destination')));
  });
}
