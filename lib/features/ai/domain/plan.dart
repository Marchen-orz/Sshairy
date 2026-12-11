/// What the client, not the model, says about one planned step.
enum PlanStepStatus { planned, running, done, failed, unknown }

class PlanStep {
  const PlanStep(this.title, this.refs);
  final String title;

  /// Execution IDs or evidence IDs from this turn that carry out the step.
  final List<String> refs;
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
