import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/adapters/model_provider.dart';
import 'package:sshairy/features/ai/application/configuration.dart';
import 'package:sshairy/features/ai/application/terminal_service.dart';
import 'package:sshairy/features/ai/domain/model.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/ids.dart';

class _Model implements ModelProvider {
  final requests = <ModelRequest>[];
  Stream<ModelEvent> Function()? answer;

  @override
  Stream<ModelEvent> stream(ModelRequest request, CancellationToken cancel) {
    requests.add(request);
    return answer!();
  }

  @override
  void close() {}

  static ModelEvent reply(List<String> commands) => ModelMessageComplete(
    ModelMessage(ModelRole.assistant, text: jsonEncode({'status': 'suggest', 'commands': commands})),
  );
}

void main() {
  late _Model model;
  late DateTime now;
  late AiCompletionSensitivity level;
  late AiTerminalService service;

  TerminalAiContext at(
    String draft, {
    int revision = 1,
    int historyRevision = 1,
    TerminalAiPrompt prompt = TerminalAiPrompt.recognized,
  }) => TerminalAiContext(
    sessionId: const SessionId('s'),
    target: const LocalTerminalAiTarget(LocalShellKind.bash),
    generation: 1,
    revision: revision,
    historyRevision: historyRevision,
    prompt: prompt,
    draft: draft,
  );

  setUp(() {
    model = _Model()..answer = () => Stream.value(_Model.reply(['git status', 'git stash']));
    now = DateTime.utc(2027, 1, 1, 12);
    level = AiCompletionSensitivity.medium;
    service = AiTerminalService(
      model: model,
      configuration: () => AiConfiguration(
        enabled: true,
        profile: ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://model.example/v1', model: 'test'),
        predictionEnabled: true,
      ),
      hosts: () => const [],
      specOffers: (prefix, word, {syntax = CompletionSyntax.posix}) async =>
          const {'git', 'status', 'stash', 'log', 'chmod'}.contains(word),
      sensitivity: () => level,
      now: () => now,
    );
  });
  tearDown(() => service.dispose());

  List<TerminalAiHistoryEntry> history() => [TerminalAiHistoryEntry(text: 'git pull', at: now, generation: 1)];

  test('sensitivity decides the request gap, unfinished command words and where a next command is predicted', () async {
    for (final (value, partial, recognized) in [
      (AiCompletionSensitivity.low, false, false),
      (AiCompletionSensitivity.medium, false, true),
      (AiCompletionSensitivity.high, true, true),
    ]) {
      level = value;
      expect(service.canComplete(at('gi')), partial, reason: value.name);
      expect(service.canComplete(at('g')), isFalse);
      expect(service.canComplete(at('git s')), isTrue);
      expect(service.canComplete(at('')), recognized, reason: value.name);
      expect(service.canComplete(at('', prompt: TerminalAiPrompt.semantic)), isTrue);

      now = now.add(const Duration(minutes: 10));
      Duration? deferred;
      await service.complete(at('git s', revision: value.index * 2), const [], CancellationToken());
      service.invalidate();
      await service.complete(
        at('git s', revision: value.index * 2 + 1),
        const [],
        CancellationToken(),
        onDeferred: (delay) => deferred = delay,
      );
      expect(deferred, value.interval);
    }
  });

  test('a draft typed further while a request is under way takes its answer, or asks once it ends', () async {
    final first = StreamController<ModelEvent>();
    model.answer = () => first.stream;
    final started = service.complete(at('git '), const [], CancellationToken());
    final fits = service.complete(at('git sta', revision: 2), const [], CancellationToken());
    await pumpEventQueue();
    expect(model.requests, hasLength(1));
    first.add(_Model.reply(['git status']));
    await first.close();
    expect(await started, 'git status');
    expect(await fits, 'git status');
    expect(model.requests, hasLength(1));

    now = now.add(const Duration(seconds: 1));
    final second = StreamController<ModelEvent>();
    model.answer = () => second.stream;
    final cancel = CancellationToken();
    final dropped = service.complete(at('git l', revision: 3), const [], cancel);
    await pumpEventQueue();
    cancel.cancel();
    model.answer = () => Stream.value(_Model.reply(['git log']));
    now = now.add(const Duration(seconds: 1));
    final next = service.complete(at('git lo', revision: 4), const [], CancellationToken());
    expect(await dropped, isNull);
    expect(await next, 'git log');
    unawaited(second.close());
  });

  test('a prediction is asked once per command and stays for typing along it or coming back', () async {
    final cancel = CancellationToken();
    final pending = StreamController<ModelEvent>();
    model.answer = () => pending.stream;
    final lost = service.complete(at(''), history(), cancel);
    await pumpEventQueue();
    cancel.cancel();
    expect(await lost, isNull);
    unawaited(pending.close());

    // A cancelled request answered nothing, so the same prompt may ask again.
    now = now.add(const Duration(seconds: 1));
    model.answer = () => Stream.value(_Model.reply(['git status']));
    expect(await service.complete(at('', revision: 2), history(), CancellationToken()), 'git status');
    expect(model.requests, hasLength(2));
    now = now.add(const Duration(minutes: 1));
    expect(service.cachedCompletions(at('g', revision: 3)), ['git status']);
    expect(await service.complete(at('', revision: 4), history(), CancellationToken()), 'git status');
    expect(model.requests, hasLength(2));
    expect(service.cachedCompletions(at('', historyRevision: 2)), isEmpty);
  });

  test('a prediction skips the command that just ran and knows permission modes', () async {
    TerminalAiHistoryEntry ran(String text) => TerminalAiHistoryEntry(text: text, at: now, generation: 1);
    model.answer = () => Stream.value(_Model.reply(['git status', 'git log']));
    expect(await service.complete(at(''), [ran('git status')], CancellationToken()), 'git log');

    now = now.add(const Duration(seconds: 1));
    model.answer = () => Stream.value(_Model.reply(['chmod +x other.sh', 'chmod +x run.sh']));
    expect(
      await service.complete(at('', historyRevision: 2), [ran('./run.sh')], CancellationToken()),
      'chmod +x run.sh',
    );
  });

  test('a cut-off reply does not pause completion; service errors pause it briefly, then longer', () async {
    expect((await _tokens(service, model, at('git s'))), 1024);
    service.invalidate();
    now = now.add(const Duration(seconds: 1));
    model.answer = () => Stream.error(const ModelFailure('modelTruncated'));
    await service.complete(at('git s', revision: 2), const [], CancellationToken());

    Future<Duration?> fail(int revision, String code) async {
      now = now.add(const Duration(seconds: 1));
      model.answer = () => Stream.error(ModelFailure(code));
      await service.complete(at('git s', revision: revision), const [], CancellationToken());
      Duration? deferred;
      await service.complete(
        at('git s', revision: revision + 1),
        const [],
        CancellationToken(),
        onDeferred: (delay) => deferred = delay,
      );
      return deferred;
    }

    expect(await fail(3, 'modelTruncated'), AiCompletionSensitivity.medium.interval);
    expect(await fail(5, 'modelNetworkError'), const Duration(seconds: 5));
    now = now.add(const Duration(seconds: 5));
    expect(await fail(7, 'modelNetworkError'), const Duration(seconds: 10));
  });

  test('DeepSeek is asked not to think with its own switch, other models with the standard one', () {
    Map<String, Object?> body(String model) => encodeModelRequest(
      ModelRequest(
        profile: ModelProfile(
          protocol: ModelProtocol.openai,
          endpoint: 'http://127.0.0.1/v1',
          model: model,
          reasoningEffort: ReasoningEffort.off,
        ),
        system: '',
        messages: [ModelMessage(ModelRole.user, text: 'hi')],
      ),
    );
    final deepSeek = body('vendor/DeepSeek-flash');
    expect(deepSeek['thinking'], {'type': 'disabled'});
    expect(deepSeek.keys, isNot(contains('reasoning_effort')));
    expect(body('gpt-test')['reasoning_effort'], 'none');
    expect(body('gpt-test').keys, isNot(contains('thinking')));
  });

  test('a stored completion delay becomes the nearest sensitivity', () {
    AiCompletionSensitivity read(Map<String, dynamic> json) =>
        Settings.fromJson(json).get(SettingKeys.aiCompletionSensitivity);
    expect(read({}), AiCompletionSensitivity.medium);
    expect(read({'aiCompletionDelay': 300}), AiCompletionSensitivity.high);
    expect(read({'aiCompletionDelay': 500}), AiCompletionSensitivity.medium);
    expect(read({'aiCompletionDelay': 2000}), AiCompletionSensitivity.low);
    expect(read({'aiCompletionDelay': 300, 'aiCompletionSensitivity': 'low'}), AiCompletionSensitivity.low);
  });
}

Future<int> _tokens(AiTerminalService service, _Model model, TerminalAiContext context) async {
  await service.complete(context, const [], CancellationToken());
  return model.requests.last.profile.maxOutputTokens;
}
