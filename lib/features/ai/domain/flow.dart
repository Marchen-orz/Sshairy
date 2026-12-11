import 'plan.dart';

/// A saved troubleshooting flow: fixed diagnostics templates and checks. It holds no host, command, output or evidence.
class DiagnosticFlow {
  DiagnosticFlow({
    required this.id,
    required this.name,
    required List<String> templates,
    required List<PlanCheck> checks,
  }) : templates = List.unmodifiable(templates),
       checks = List.unmodifiable(checks);

  static const maxFlows = 50;
  final String id, name;
  final List<String> templates;
  final List<PlanCheck> checks;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'templates': templates,
    'checks': [
      for (final check in checks)
        {
          'id': check.id,
          'title': check.title,
          'template': ?check.template,
          'field': ?check.field,
          'op': ?check.op,
          'value': ?check.value,
        },
    ],
  };

  /// Rejects anything but the exact saved shape, so a hand-edited file cannot smuggle in other steps.
  static DiagnosticFlow fromJson(Map<String, Object?> json, Set<String> knownTemplates) {
    const keys = {'id', 'name', 'templates', 'checks'};
    final templates = json['templates'], checks = json['checks'];
    if (json.keys.any((key) => !keys.contains(key)) ||
        json['id'] is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(json['id'] as String) ||
        json['name'] is! String ||
        (json['name'] as String).trim().isEmpty ||
        (json['name'] as String).length > 80 ||
        templates is! List ||
        templates.isEmpty ||
        templates.length > 8 ||
        templates.any((template) => template is! String || !knownTemplates.contains(template)) ||
        checks is! List ||
        checks.length > 8) {
      throw const FormatException('flow');
    }
    final parsed = <PlanCheck>[];
    for (final check in checks) {
      const checkKeys = {'id', 'title', 'template', 'field', 'op', 'value'};
      if (check is! Map ||
          check.keys.any((key) => !checkKeys.contains(key)) ||
          check['id'] is! String ||
          check['title'] is! String ||
          (check['template'] != null && !templates.contains(check['template'])) ||
          (check['op'] != null && !planCheckOperators.contains(check['op'])) ||
          ((check['op'] == null) != (check['field'] == null)) ||
          (check['field'] != null && check['field'] is! String) ||
          (check['value'] != null && check['value'] is! String && check['value'] is! num && check['value'] is! bool)) {
        throw const FormatException('flow');
      }
      parsed.add(
        PlanCheck(
          id: check['id'] as String,
          title: check['title'] as String,
          template: check['template'] as String?,
          field: check['field'] as String?,
          op: check['op'] as String?,
          value: check['value'],
        ),
      );
    }
    return DiagnosticFlow(
      id: json['id'] as String,
      name: (json['name'] as String).trim(),
      templates: templates.cast<String>(),
      checks: parsed,
    );
  }
}
