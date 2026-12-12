import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/terminal/api.dart' show terminalAiRedactSensitiveLines;

void main() {
  test('terminal text joins the draft as a text attachment until the draft is full', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final composer = container.read(agentComposerProvider.notifier)..setGoal('why did this fail?');
    expect(composer.attachText('web-1 selection', 'E: Unable to locate package foo'), isTrue);
    final draft = container.read(agentComposerProvider);
    expect(draft.goal, 'why did this fail?');
    expect(draft.attachments.single.name, 'web-1 selection');
    expect(draft.attachments.single.content, 'E: Unable to locate package foo');
    for (var i = 1; i < AgentAttachmentLimits.count; i++) {
      expect(composer.attachText('screen $i', 'line $i'), isTrue);
    }
    expect(composer.attachText('one too many', 'x'), isFalse);
    expect(container.read(agentComposerProvider).attachments, hasLength(AgentAttachmentLimits.count));
  });

  test('sensitive values are masked before they reach the draft', () {
    final masked = terminalAiRedactSensitiveLines('ok\nexport API_KEY=abc123\nfine');
    expect(masked.text, 'ok\nexport API_KEY=[REDACTED]\nfine');
  });
}
