import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/domain/plan.dart';

void main() {
  const free = PlanCheck(
    id: 'free',
    title: 'enough free memory',
    field: 'data.memory.availableKib',
    op: 'ge',
    value: 500,
  );
  const manual = PlanCheck(id: 'look', title: 'the page loads');

  test('the client reads the field and compares; a check without a rule is never decided', () {
    final data = {
      'data': {
        'memory': {'availableKib': 512},
        'kernel': '6.8.0',
      },
    };
    expect(evaluatePlanCheck(free, planFieldValue(data, 'data.memory.availableKib')), isTrue);
    expect(evaluatePlanCheck(free, 499), isFalse);
    expect(evaluatePlanCheck(free, planFieldValue(data, 'data.memory.missing')), isNull);
    expect(evaluatePlanCheck(free, '512'), isNull, reason: 'no silent text-to-number coercion');
    const kernel = PlanCheck(id: 'k', title: 'new kernel', field: 'data.kernel', op: 'contains', value: '6.8');
    expect(evaluatePlanCheck(kernel, planFieldValue(data, 'data.kernel')), isTrue);
    expect(evaluatePlanCheck(manual, 1), isNull);
  });

  test('the outcome follows the changes first, then the fixed checks', () {
    ChangeOutcome outcome(
      List<String> states, {
      List<PlanCheck> checks = const [free],
      Map<String, PlanCheckResult> results = const {},
      bool before = true,
    }) => changeOutcome(changeStates: states, checks: checks, results: results, checksBeforeLastChange: before);
    const pass = PlanCheckResult(passed: true, evidenceId: 'E2', actual: 600);
    const fail = PlanCheckResult(passed: false, evidenceId: 'E2', actual: 10);
    expect(outcome([]), ChangeOutcome.notRun);
    expect(outcome(['completed', 'failed']), ChangeOutcome.changeFailed);
    expect(outcome(['outcomeUnknown']), ChangeOutcome.unknown);
    expect(outcome(['completed'], results: {'free': fail}), ChangeOutcome.verificationFailed);
    expect(outcome(['completed'], results: {'free': pass}), ChangeOutcome.verified);
    expect(outcome(['completed'], results: {'free': pass}, before: false), ChangeOutcome.needsReview);
    expect(outcome(['completed'], checks: const [free, manual], results: {'free': pass}), ChangeOutcome.needsReview);
    expect(outcome(['completed'], checks: const []), ChangeOutcome.needsReview);
    expect(outcome(['completed']), ChangeOutcome.needsReview, reason: 'not checked yet');
  });
}
