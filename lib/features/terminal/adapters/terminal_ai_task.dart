part of 'terminal_session.dart';

/// One inline AI task in this terminal. Its only action is a command line at this terminal's prompt.
class _AiTask {
  _AiTask(this.instruction, this.maxSteps, AiTextStyle style)
    : sgr = switch (style) {
        // The renderer dims SGR 2 toward black, which a light theme's dark text barely shows; its gray reads faint in both.
        AiTextStyle.italicFaint => '\x1b[3;90m',
        AiTextStyle.italic => '\x1b[3m',
        AiTextStyle.faint => '\x1b[90m',
        AiTextStyle.plain => '',
      };
  final String instruction;
  final int maxSteps;

  /// Set before our text so it reads apart from shell output; SGR survives the line breaks until the reset.
  final String sgr;
  final cancel = CancellationToken();
  final executed = <String>[];
  final steps = <TerminalAiStep>[];
  StreamSubscription<void>? changes;
  Completer<void>? _wake;
  _PendingCommandResult? pending;
  var auto = false, thinking = false, awaiting = false, submitted = false;

  /// The current note inside screen or tmux, which own every line of the terminal, so it floats beside the cursor.
  String? note;

  /// The last note shown, remembered for follow-ups; [streamed] is how much of the current note is on screen.
  String? reply;
  var streamed = '';

  /// Our ✦ text holds the cursor on a line the shell does not know about, since input sequence [printedAt].
  var lineOpen = false, printedAt = 0;

  Future<void> sleep() => (_wake = Completer<void>()).future;

  void wake() {
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  /// Called for every submitted line; only the one after this task filled its command counts.
  void submit(_PendingCommandResult? result) {
    if (!awaiting) return;
    awaiting = false;
    submitted = true;
    note = null;
    pending = result;
    wake();
  }
}

/// What an inline task hands to Airy: its request, the commands it ran and its last note.
class _AiHandoff {
  _AiHandoff(_AiTask task, this.sequence, this.generation)
    : instruction = task.instruction,
      executed = List.unmodifiable(task.executed),
      reply = task.reply,
      note = task.note;
  final String instruction;
  final List<String> executed;
  final String? reply, note;
  final int sequence, generation;
  bool get useful => executed.isNotEmpty || (reply?.isNotEmpty ?? false);
}

final _aiTaskUnsafe = RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]');

String _aiClean(String text) => String.fromCharCodes(text.replaceAll(_aiTaskUnsafe, '').trim().runes.take(1024));

extension _TerminalAiTask on TerminalSession {
  /// [restore] gives the shell back a fresh prompt when our ✦ text still holds its line.
  void _stopAiTask({bool restore = false}) {
    final task = _aiTask;
    if (task == null) return;
    _aiTask = null;
    task.cancel.cancel();
    _rememberAiExchange(task);
    unawaited(task.changes?.cancel());
    task.wake();
    if (_closed) return;
    if (restore) {
      _aiReturnLine(task);
      task.note = null;
    }
    final handoff = _AiHandoff(task, _inputSequence, _shellGeneration);
    _lastAiHandoff = handoff.useful || handoff.note != null ? handoff : null;
    _aiTaskChanged();
  }

  /// Stays until the next input once the task ended.
  String? get _aiNote => _terminal.isUsingAltBuffer ? _aiTaskOrLast?.note : null;

  _AiHandoff? get _aiHandoff => switch (_aiTaskOrLast) {
    final handoff? when _aiTask != null || handoff.useful => handoff,
    _ => null,
  };

  /// The running task, or the one that just ended while nothing has been typed since, for handing to Airy.
  _AiHandoff? get _aiTaskOrLast {
    if (_aiTask case final task?) return _AiHandoff(task, _inputSequence, _shellGeneration);
    final last = _lastAiHandoff;
    return last != null && last.sequence == _inputSequence && last.generation == _shellGeneration ? last : null;
  }

  void _setAiTaskAuto(bool value) {
    final task = _aiTask;
    if (task == null || task.auto == value) return;
    task.auto = value;
    task.wake();
    _aiTaskChanged();
  }

  void _setAiTaskThinking(_AiTask task, bool value) {
    task.thinking = value;
    if (identical(_aiTask, task) && !_closed) _aiTaskChanged();
  }

  void _rememberAiExchange(_AiTask task) {
    final reply = task.reply;
    if (reply == null || reply.isEmpty) return;
    _aiExchanges.add(TerminalAiExchange(request: task.instruction, reply: reply, generation: _shellGeneration));
    while (_aiExchanges.length > 3) {
      _aiExchanges.removeAt(0);
    }
  }

  /// Local-only text between commands: never sent to the shell and outside every command's result interval.
  void _aiPrint(_AiTask task, String text) {
    final clean = _aiClean(text);
    if (clean.isEmpty) return;
    _aiEmit(task, clean, start: true);
  }

  /// Writes the part of a note not yet on screen, opening its ✦ line with the first part.
  void _aiStream(_AiTask task, String text) {
    var clean = String.fromCharCodes(text.replaceAll(_aiTaskUnsafe, '').trimLeft().runes.take(1024));
    // A partial reply may end inside a surrogate pair; its second half comes with the next part.
    if (clean.isNotEmpty && clean.codeUnitAt(clean.length - 1) & 0xfc00 == 0xd800) {
      clean = clean.substring(0, clean.length - 1);
    }
    final shown = task.streamed;
    if (clean.length <= shown.length || !clean.startsWith(shown)) return;
    _aiEmit(task, clean.substring(shown.length), start: shown.isEmpty);
    task.streamed = clean;
  }

  void _aiEmit(_AiTask task, String text, {required bool start}) {
    if (_terminal.isUsingAltBuffer) {
      task.note = start ? text : '${task.note ?? ''}$text';
      if (identical(_aiTask, task)) _aiTaskChanged();
      return;
    }
    final body = text.replaceAll('\n', '\r\n  ');
    final data = start
        ? '${task.lineOpen ? '\r\n' : '\r\x1b[K'}\x1b[35m✦\x1b[0m ${task.sgr}$body\x1b[0m'
        : '${task.sgr}$body\x1b[0m';
    if (!task.lineOpen) task.printedAt = _inputSequence;
    task.lineOpen = true;
    _terminal.write(data);
    if (_mirrorOut.hasListener) _mirrorOut.add(Uint8List.fromList(utf8.encode(data)));
  }

  Future<bool> _aiUntil(_AiTask task, bool Function() done, Duration? timeout) async {
    final end = timeout == null ? null : DateTime.now().add(timeout);
    while (!done()) {
      if (!identical(_aiTask, task) || end != null && DateTime.now().isAfter(end)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return identical(_aiTask, task);
  }

  /// Hands the line back to the shell with an empty Enter; never when the user has typed since, as it would submit that.
  bool _aiReturnLine(_AiTask task) {
    if (!task.lineOpen) return true;
    if (_inputSequence != task.printedAt || _terminal.onOutput == null) return false;
    task.lineOpen = false;
    _semanticInput = false;
    _markCommandSubmitted();
    _terminal.onOutput!('\r');
    return true;
  }

  /// Waits for the shell's fresh empty prompt; null once the user types there first or [timeout] passes.
  /// With no timeout it waits out a running command, which may ask the user questions of its own.
  Future<TerminalAiContext?> _aiPrompt(_AiTask task, {Duration? timeout = const Duration(seconds: 10)}) async {
    if (!_aiReturnLine(task)) return null;
    var current = readAiContext();
    await _aiUntil(task, () => (current = readAiContext()).ready, timeout);
    return identical(_aiTask, task) && current.ready && current.draft!.isEmpty ? current : null;
  }

  /// Fills [command] and returns the line the user, or auto mode on an exact echo, submitted; null when none was.
  /// Waits for its result record, which may be lost or withheld; the command still ran.
  Future<String?> _aiRun(_AiTask task, TerminalAiContext prompt, String command) async {
    final filled = await acceptAiDraft(prompt, command, cancel: task.cancel, isCurrent: () => identical(_aiTask, task));
    if (filled != InsertResult.sent || !identical(_aiTask, task)) return null;
    task
      ..pending = null
      ..submitted = false
      ..awaiting = true;
    while (identical(_aiTask, task) && !task.submitted) {
      // A slow echo still gets submitted: auto waits until it matches, the user presses Enter or turns auto off.
      final echoed =
          task.auto &&
          await _aiUntil(
            task,
            () => task.submitted || !task.auto || pendingOutputBytes == 0 && _echoedCommand() == command,
            null,
          );
      if (echoed && !task.submitted && task.auto) {
        _submitCommand();
        _terminal.onOutput?.call('\r');
      } else if (!task.submitted && identical(_aiTask, task)) {
        await task.sleep();
      }
    }
    task.awaiting = false;
    final pending = task.pending;
    if (!identical(_aiTask, task) || !task.submitted) return null;
    if (pending != null) await Future.any<Object?>([pending.done.future, task.cancel.whenCancelled]);
    return identical(_aiTask, task) ? pending?.entry.text ?? command : null;
  }

  Future<void> _startAiTask(
    TerminalAiService service,
    String instruction,
    String Function(TerminalAiFailure) describe, {
    int maxSteps = 12,
    AiTextStyle style = AiTextStyle.italicFaint,
    bool streamOutput = true,
  }) async {
    var context = readAiContext();
    if (_aiTask != null || instruction.trim().isEmpty || !service.canGenerate(context)) return;
    final task = _aiTask = _AiTask(instruction.trim(), maxSteps, style);
    task.changes = service.changes.listen((_) {
      if (identical(_aiTask, task)) _stopAiTask();
    });
    _aiTaskChanged();
    try {
      if (context.draft!.isNotEmpty) {
        final erased = await _eraseAiDraft(context, task.cancel, () => identical(_aiTask, task));
        if (erased != InsertResult.sent || !identical(_aiTask, task)) return;
        context = readAiContext();
      }
      final previous = readAiExchanges(context);
      var heading = task.instruction;
      while (identical(_aiTask, task) && context.ready && context.draft!.isEmpty) {
        final sequence = _inputSequence, history = readAiHistory(context);
        final stepsLeft = task.maxSteps - task.executed.length;
        _aiPrint(task, heading);
        _setAiTaskThinking(task, true);
        task.streamed = '';
        TerminalAiGeneration step;
        var failed = false;
        try {
          step = await service.generate(
            context,
            task.instruction,
            task.cancel,
            history: history,
            steps: List.unmodifiable(task.steps),
            stepsLeft: stepsLeft,
            previous: previous,
            onMessage: streamOutput && stepsLeft > 0
                ? (partial) {
                    if (identical(_aiTask, task) && _inputSequence == sequence) _aiStream(task, partial);
                  }
                : null,
          );
        } on TerminalAiFailure catch (failure) {
          if (failure.reason == TerminalAiFailureReason.cancelled) return;
          failed = true;
          step = TerminalAiGeneration(TerminalAiGenerationKind.done, message: describe(failure));
        } finally {
          _setAiTaskThinking(task, false);
        }
        // A `cd` result may still be resolving the directory; reconnects stop the task in _resetCommandDraft.
        if (!identical(_aiTask, task) || _inputSequence != sequence) return;
        // An over-budget plan must not appear as a new action or become the next task's context.
        if (stepsLeft <= 0 && step.kind == TerminalAiGenerationKind.command) return;
        final message = _aiClean(step.message ?? '');
        if (!failed && task.streamed.isNotEmpty && message.startsWith(task.streamed.trimRight())) {
          _aiStream(task, message);
        } else {
          _aiPrint(task, message);
        }
        task.streamed = '';
        if (!failed && message.isNotEmpty) task.reply = message;
        final command = step.kind == TerminalAiGenerationKind.command ? step.command : null;
        final prompt = await _aiPrompt(task);
        if (command == null || prompt == null || !validTerminalAiCommand(command)) return;
        final ran = await _aiRun(task, prompt, command);
        if (ran == null) return;
        task.executed.add(ran);
        task.steps.add((command: command, message: message, submittedAt: task.pending?.entry.at, callId: step.callId));
        final next = await _aiPrompt(task, timeout: null);
        if (next == null) return;
        context = next;
        heading = '';
      }
    } finally {
      if (identical(_aiTask, task)) _stopAiTask();
    }
  }
}
