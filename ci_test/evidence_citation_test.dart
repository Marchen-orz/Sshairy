import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/ai/adapters/markdown_view.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/l10n/app_localizations.dart';

AgentEvidence _evidence(String id, Map<String, Object?> data) => AgentEvidence(
  id: id,
  executionId: 'x-$id',
  capability: 'command.execute',
  target: 'web-1',
  collectedAt: DateTime(2026, 12, 11, 9, 30),
  data: data,
);

void main() {
  final evidence = {
    'E1': _evidence('E1', {'exitCode': 0, 'text': 'Filesystem Size\n/dev/sda1 20G\n/dev/sdb1 99G\n'}),
    'E2': _evidence('E2', {
      'data': {
        'memory': {'total': 2048},
        'mounts': [
          {'path': '/'},
        ],
      },
    }),
  };

  test('lines and fields resolve only inside the evidence', () {
    expect(resolveCitation('E1', 'L2', evidence)!.excerpt, '/dev/sda1 20G');
    expect(resolveCitation('E1', 'L2-3', evidence)!.excerpt, '/dev/sda1 20G\n/dev/sdb1 99G');
    expect(resolveCitation('E1', 'L9', evidence), isNull);
    expect(resolveCitation('E1', 'L3-2', evidence), isNull);
    expect(resolveCitation('E2', 'data.memory.total', evidence)!.excerpt, '2048');
    expect(resolveCitation('E2', 'data.mounts.0.path', evidence)!.excerpt, '/');
    expect(resolveCitation('E2', 'data.memory.free', evidence), isNull);
    expect(resolveCitation('E2', 'L1', evidence), isNull, reason: 'structured results have no lines');
    expect(resolveCitation('E7', null, evidence), isNull);
    expect(resolveCitation('E1', null, evidence)!.excerpt, contains('/dev/sdb1'));
  });

  testWidgets('a checked citation opens what it cites; an unknown one stays unchecked text', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: AiMarkdown(
            data: '/ has 20G [E1:L2]; memory is fine [E9]. Code `[E1]` stays code.',
            evidence: evidence,
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('ai-evidence-E1')), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-evidence-E9')), findsNothing);
    expect(find.text('[E9]'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-evidence-E1')));
    await tester.pumpAndSettle();
    expect(find.text('/dev/sda1 20G'), findsOneWidget);
    expect(find.textContaining('web-1'), findsOneWidget);
  });
}
