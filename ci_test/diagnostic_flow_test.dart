import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/application/flows.dart';
import 'package:sshairy/features/ai/domain/flow.dart';
import 'package:sshairy/features/ai/domain/plan.dart';
import 'package:sshairy/foundation/data_dir.dart';

const _templates = {'systemSummary', 'storageCapacity'};

void main() {
  test('a flow keeps only templates and checks, and refuses anything else', () {
    final flow = DiagnosticFlow(
      id: 'f1',
      name: 'disk full',
      templates: const ['storageCapacity'],
      checks: const [
        PlanCheck(
          id: 'root',
          title: '/ under 90%',
          template: 'storageCapacity',
          field: 'data.filesystems.0.usedKib',
          op: 'lt',
          value: 900,
        ),
        PlanCheck(id: 'look', title: 'app responds'),
      ],
    );
    final again = DiagnosticFlow.fromJson(flow.toJson(), _templates);
    expect(again.toJson(), flow.toJson());
    for (final bad in [
      {...flow.toJson(), 'command': 'rm -rf /'},
      {
        ...flow.toJson(),
        'templates': ['shell'],
      },
      {...flow.toJson(), 'templates': const <String>[]},
      {
        ...flow.toJson(),
        'checks': [
          {'id': 'x', 'title': 'x', 'template': 'systemSummary', 'field': 'data.kernel', 'op': 'eq', 'value': '6'},
        ],
      },
    ]) {
      expect(() => DiagnosticFlow.fromJson(bad, _templates), throwsFormatException, reason: '$bad');
    }
  });

  test('flows are saved to and deleted from ai_flows.json', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-flows-');
    addTearDown(() => dir.deleteSync(recursive: true));
    ProviderContainer open() => ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    final first = open();
    expect(first.read(diagnosticFlowsProvider), isEmpty);
    expect(
      await first.read(diagnosticFlowsProvider.notifier).save(' slow host ', const ['systemSummary'], const []),
      isTrue,
    );
    first.dispose();
    final second = open();
    addTearDown(second.dispose);
    final saved = second.read(diagnosticFlowsProvider).single;
    expect(saved.name, 'slow host');
    expect(saved.templates, ['systemSummary']);
    await second.read(diagnosticFlowsProvider.notifier).delete(saved.id);
    expect(second.read(diagnosticFlowsProvider), isEmpty);
  });
}
