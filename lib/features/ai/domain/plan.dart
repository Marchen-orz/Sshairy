/// What the client, not the model, says about one planned step.
enum PlanStepStatus { planned, running, done, failed, unknown }

class PlanStep {
  const PlanStep(this.title, this.refs, {this.template});
  final String title;

  /// Execution IDs or evidence IDs from this turn that carry out the step.
  final List<String> refs;

  /// A saved flow's step: carried out by any diagnostics of this template in the turn.
  final String? template;
}

/// The derived status: the states of the linked execution cards, with failure and doubt taking precedence.
PlanStepStatus derivePlanStepStatus(Iterable<String?> states) {
  final known = states.whereType<String>().toList();
  if (known.isEmpty) return PlanStepStatus.planned;
  if (known.any((state) => state == 'failed' || state == 'cancelled')) return PlanStepStatus.failed;
  if (known.any((state) => state == 'outcomeUnknown' || state == 'interrupted')) return PlanStepStatus.unknown;
  if (known.every((state) => state == 'completed')) return PlanStepStatus.done;
  return PlanStepStatus.running;
}

/// A verification check fixed before the change. Without [field] and [op] only a person can judge it.
class PlanCheck {
  const PlanCheck({required this.id, required this.title, this.template, this.field, this.op, this.value});
  final String id, title;
  final String? template, field, op;
  final Object? value;

  bool get deterministic => field != null && op != null;

  bool sameAs(PlanCheck other) =>
      id == other.id &&
      title == other.title &&
      template == other.template &&
      field == other.field &&
      op == other.op &&
      value == other.value;
}

/// What the client found for one check against one piece of evidence.
class PlanCheckResult {
  const PlanCheckResult({required this.passed, required this.evidenceId, required this.actual});
  final bool passed;
  final String evidenceId;
  final Object? actual;
}

const planCheckOperators = {'eq', 'ne', 'lt', 'le', 'gt', 'ge', 'contains'};

/// The value at [path] in [data]; numeric segments index lists. Null when absent.
Object? planFieldValue(Map<String, Object?> data, String path) {
  Object? value = data;
  for (final segment in path.split('.')) {
    final index = int.tryParse(segment);
    if (value is Map && value.containsKey(segment)) {
      value = value[segment];
    } else if (value is List && index != null && index >= 0 && index < value.length) {
      value = value[index];
    } else {
      return null;
    }
  }
  return value;
}

/// Null when the check has no rule, the field is missing, or the values cannot be compared that way.
bool? evaluatePlanCheck(PlanCheck check, Object? actual) {
  if (!check.deterministic || actual == null) return null;
  final expected = check.value;
  if (check.op == 'contains') {
    if (actual is String && expected is String) return actual.contains(expected);
    if (actual is List) return actual.contains(expected);
    return null;
  }
  if (check.op == 'eq') return actual == expected || (actual is num && expected is num && actual == expected);
  if (check.op == 'ne') return !(actual == expected || (actual is num && expected is num && actual == expected));
  if (actual is! num || expected is! num) return null;
  return switch (check.op) {
    'lt' => actual < expected,
    'le' => actual <= expected,
    'gt' => actual > expected,
    'ge' => actual >= expected,
    _ => null,
  };
}

/// The client's verdict on the turn's changes, never the model's.
enum ChangeOutcome { notRun, changeFailed, unknown, verificationFailed, verified, needsReview }

ChangeOutcome changeOutcome({
  required Iterable<String> changeStates,
  required Iterable<PlanCheck> checks,
  required Map<String, PlanCheckResult> results,
  required bool checksBeforeLastChange,
}) {
  final states = changeStates.toList();
  if (states.isEmpty) return ChangeOutcome.notRun;
  if (states.any((state) => state == 'failed' || state == 'cancelled')) return ChangeOutcome.changeFailed;
  if (states.any((state) => state != 'completed')) return ChangeOutcome.unknown;
  final all = checks.toList();
  if (all.any((check) => results[check.id]?.passed == false)) return ChangeOutcome.verificationFailed;
  if (all.isNotEmpty &&
      checksBeforeLastChange &&
      all.every((check) => check.deterministic && results[check.id]?.passed == true)) {
    return ChangeOutcome.verified;
  }
  return ChangeOutcome.needsReview;
}
