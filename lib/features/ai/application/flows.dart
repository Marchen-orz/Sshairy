import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/json_file.dart';
import '../../monitor/api.dart' show DiagnosticTemplate;
import '../domain/flow.dart';
import '../domain/plan.dart';

final _templates = {for (final template in DiagnosticTemplate.values) template.name};

final diagnosticFlowsProvider = NotifierProvider<DiagnosticFlows, List<DiagnosticFlow>>(DiagnosticFlows.new);

/// Saved flows in `ai_flows.json`; a user's own data, never a new way to run commands.
class DiagnosticFlows extends Notifier<List<DiagnosticFlow>> {
  late JsonFile _file;

  @override
  List<DiagnosticFlow> build() {
    _file = JsonFile('${ref.watch(dataDirProvider)}/ai_flows.json', validate: _validate);
    try {
      return _decode(_file.read());
    } on Object {
      return const [];
    }
  }

  static void _validate(Map<String, dynamic> document) => _decode(document);

  static List<DiagnosticFlow> _decode(Map<String, dynamic>? document) {
    if (document == null) return const [];
    if (document.keys.any((key) => !const {'schemaVersion', 'revision', 'flows'}.contains(key))) {
      throw const FormatException('flows');
    }
    final flows = document['flows'];
    if (flows is! List || flows.length > DiagnosticFlow.maxFlows) throw const FormatException('flows');
    return List.unmodifiable([
      for (final flow in flows) DiagnosticFlow.fromJson((flow as Map).cast<String, Object?>(), _templates),
    ]);
  }

  Future<void> _save(List<DiagnosticFlow> flows) async {
    await _file.write({
      'flows': [for (final flow in flows) flow.toJson()],
    });
    state = List.unmodifiable(flows);
  }

  /// Only templates and checks; false when the list is full or there is nothing to keep.
  Future<bool> save(String name, List<String> templates, List<PlanCheck> checks) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || state.length >= DiagnosticFlow.maxFlows) return false;
    final flow = DiagnosticFlow.fromJson(
      DiagnosticFlow(
        id: newId(),
        name: trimmed.length > 80 ? trimmed.substring(0, 80) : trimmed,
        templates: templates.take(8).toList(),
        checks: checks.take(8).toList(),
      ).toJson(),
      _templates,
    );
    await _save([...state, flow]);
    return true;
  }

  Future<void> delete(String id) => _save([...state.where((flow) => flow.id != id)]);
}
