part of 'terminal_session.dart';

/// Observe only frames Flutter already draws; no background polling or extra frames for AI.
class _AiFrames {
  static final listeners = <VoidCallback>{};
  static bool _installed = false;
  static void add(VoidCallback listener) {
    if (!_installed) {
      _installed = true;
      WidgetsBinding.instance.addPersistentFrameCallback((_) {
        for (final callback in listeners.toList()) {
          callback();
        }
      });
    }
    listeners.add(listener);
  }
}

extension _TerminalAiPane on _TerminalPaneState {
  bool get _terminalCompositionReady {
    final root = _view.currentContext;
    if (root == null) return false;
    bool? composing;
    void visit(Element element) {
      if (composing != null) return;
      if (element is StatefulElement && element.state is TextInputClient) {
        final value = (element.state as TextInputClient).currentTextEditingValue;
        if (value == null) {
          composing = true;
        } else if (value.composing.isCollapsed) {
          composing = false;
        } else if (widget.compact) {
          // Mobile soft keyboards underline the active ASCII word as composing even after characters reach the shell;
          // only treat non-ASCII IME pre-edit (e.g. CJK pinyin) as active composition.
          final slice = value.composing.textInside(value.text);
          composing = slice.codeUnits.any((c) => c > 0x7F);
        } else {
          composing = true;
        }
      } else {
        element.visitChildren(visit);
      }
    }

    visit(root as Element);
    return composing == false;
  }

  void _bindAiService(TerminalAiService service) {
    if (identical(_aiService, service)) return;
    _aiChanges?.cancel();
    _cancelAiCompletion();
    _aiService = service;
    _aiChanges = service.changes.listen((_) {
      _cancelAiCompletion();
      if (mounted) _update(() => _inlineAiOpen = false);
      _scheduleAi();
    });
    _scheduleAi();
  }

  void _stopAiFrames() {
    _AiFrames.listeners.remove(_aiFrameCallback);
    _aiFrameListening = false;
  }

  void _aiFrame() {
    if (!mounted) return;
    final ready = _terminalCompositionReady;
    if (_aiLastCompositionReady != ready) {
      _aiLastCompositionReady = ready;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _update(() {});
        _scheduleAi();
      });
    }
    final expected = _aiCompletionContext, current = _session.readAiContext();
    if (expected != null && (!ready || !sameTerminalAiContext(expected, current))) {
      if (ready && _carryAiCandidate(current)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _update(() {});
        });
        return;
      }
      _cancelAiCompletion(next: ready ? current : null);
      _scheduleAi();
    }
  }

  /// Typing along the ghost text keeps it and only shortens it, as editors do; any other change drops it.
  bool _carryAiCandidate(TerminalAiContext current) {
    final candidate = _aiCandidate, expected = _aiCompletionContext, draft = current.draft;
    if (candidate == null ||
        expected == null ||
        draft == null ||
        draft.isEmpty ||
        candidate.length <= draft.length ||
        !candidate.startsWith(draft) ||
        !sameTerminalAiContext(expected, current, draft: false) ||
        !(_ghostFromHistory ? _ghostEligible(current) : _completionEligible(current))) {
      return false;
    }
    _aiCompletionContext = current;
    return true;
  }

  void _scheduleAi() {
    if (!mounted || _aiScheduled) return;
    _aiScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _aiScheduled = false;
      if (!mounted) return;
      _syncAi();
    });
  }

  /// Drops what is shown or waiting. A request under way goes on if [next] only types further than it: its answer may
  /// still fit, and cancelling on every key would never let one finish.
  void _cancelAiCompletion({TerminalAiContext? next}) {
    _aiTimer?.cancel();
    _aiTimer = null;
    final running = _aiRunning;
    if (running != null && !(next != null && _typesOn(running.context, next))) {
      running.cancel.cancel();
      _aiRunning = null;
    }
    if (!identical(_aiCompletionCancel, _aiRunning?.cancel)) _aiCompletionCancel?.cancel();
    _aiCompletionCancel = null;
    _aiCompletionContext = null;
    _aiCandidate = null;
    _ghostFromHistory = false;
  }

  /// [next] is [asked] with more typed, or still waiting for the echo of a key.
  bool _typesOn(TerminalAiContext asked, TerminalAiContext next) => switch (next.draft) {
    final draft? => sameTerminalAiContext(asked, next, draft: false) && draft.startsWith(asked.draft!),
    null =>
      next.prompt == TerminalAiPrompt.unknown &&
          sameTerminalAiEnvironment(asked, next) &&
          asked.historyRevision == next.historyRevision,
  };

  bool _historyGhostEnabled() => ref.read(settingsProvider).get(SettingKeys.historyGhost);

  bool _canAskOrShow(TerminalAiContext context) =>
      _aiService != null && (_aiService!.canComplete(context) || _aiService!.cachedCompletions(context).isNotEmpty);

  bool _completionEligible(TerminalAiContext context) => _ghostEligible(context) && _canAskOrShow(context);

  /// Where ghost text of any source may show: an editable, echoed, focused prompt with nothing else open.
  bool _ghostEligible(TerminalAiContext context) =>
      _promptFocused &&
      context.ready &&
      (context.draft!.isEmpty
          ? _dismissedPrediction != context.historyRevision
          : !identical(_dismissedCandidateRequest, _session.commandAssistance.value.request));

  bool get _promptFocused =>
      widget.active &&
      widget.visible &&
      _applicationActive &&
      _focus.hasFocus &&
      !_inlineAiOpen &&
      _session._aiTask == null &&
      !_searching &&
      !_composerOpen &&
      !_historyOpen &&
      !_session._historyBrowsing &&
      _terminalCompositionReady;

  void _syncAi() {
    final context = _session.readAiContext();
    final inline = _canOpenInlineAi;
    final task = _session._aiTask;
    final presentation = (
      inline,
      inline && _fixAvailable,
      inline && terminalInputIntent(context.draft ?? '') == TerminalInputIntent.naturalLanguage,
      task == null ? null : (task.auto, task.thinking),
      widget.onAskAgent != null && _session._aiHandoff != null,
      _session._aiNote,
    );
    if (_aiPresentation != presentation) _update(() => _aiPresentation = presentation);
    final ghostEligible = _ghostEligible(context);
    final eligible = ghostEligible && _canAskOrShow(context);
    final history = _historyGhostEnabled();
    final observes =
        widget.active &&
        widget.visible &&
        _applicationActive &&
        (history || (_aiService?.canGenerate(context) ?? false) || (_aiService?.canComplete(context) ?? false));
    if (observes && !_aiFrameListening) {
      _AiFrames.add(_aiFrameCallback);
      _aiFrameListening = true;
    } else if (!observes) {
      _stopAiFrames();
    }
    if (!ghostEligible || !eligible && !history) {
      final had = _aiCandidate != null;
      _cancelAiCompletion(next: _promptFocused ? context : null);
      if (had && mounted) _update(() {});
      return;
    }
    if (_aiCompletionContext != null && sameTerminalAiContext(_aiCompletionContext!, context)) return;
    if (_carryAiCandidate(context)) {
      _update(() {});
      return;
    }
    final had = _aiCandidate != null;
    _cancelAiCompletion(next: context);
    _aiCompletionContext = context;
    // Local history answers first, at once and without sending anything; the model only fills what it cannot.
    if (history) {
      if (_session.historyGhostFor(context.draft!) case final local?) {
        _update(() {
          _aiCandidate = local;
          _ghostFromHistory = true;
        });
        return;
      }
    }
    if (!eligible) {
      if (had) _update(() {});
      return;
    }
    // An earlier answer this draft still extends shows at once, without the pause or a request.
    if (_aiService!.cachedCompletions(context).firstOrNull case final cached?) {
      _update(() => _aiCandidate = cached);
      return;
    }
    if (had) _update(() {});
    final cancel = _aiCompletionCancel = CancellationToken();
    final pause = ref.read(settingsProvider).get(SettingKeys.aiCompletionSensitivity).pause;
    _aiTimer = Timer(pause, () => _requestAiCompletion(context, cancel));
  }

  Future<void> _requestAiCompletion(TerminalAiContext expected, CancellationToken cancel) async {
    bool current() =>
        mounted &&
        !cancel.isCancelled &&
        identical(_aiCompletionCancel, cancel) &&
        _completionEligible(expected) &&
        sameTerminalAiContext(expected, _session.readAiContext());
    if (!current()) return;
    var started = false;
    Duration? deferred;
    try {
      final result = await _aiService!.complete(
        expected,
        _session.readAiHistory(expected),
        cancel,
        onStarted: () {
          started = true;
          _aiRunning = (context: expected, cancel: cancel);
        },
        onDeferred: (delay) => deferred = delay,
      );
      if (current() && result == null && !started && deferred != null && deferred! > Duration.zero) {
        _aiTimer?.cancel();
        _aiTimer = Timer(deferred!, () => _requestAiCompletion(expected, cancel));
        return;
      }
      if (identical(_aiRunning?.cancel, cancel)) _aiRunning = null;
      if (!current() && mounted && !cancel.isCancelled) _showCached();
      if (!current() || result == null || !validTerminalAiCommand(result) || !result.startsWith(expected.draft!)) {
        return;
      }
      final suffix = result.substring(expected.draft!.length);
      if (suffix.isEmpty || utf8.encode(suffix).length > 2048) return;
      _update(() => _aiCandidate = result);
    } on Object {
      // Optional AI completion quietly leaves the local candidates available.
    }
  }

  /// An answer that arrived after more was typed shows at once if it still fits.
  void _showCached() {
    final context = _aiCompletionContext;
    if (context == null ||
        _aiCandidate != null ||
        !_completionEligible(context) ||
        !sameTerminalAiContext(context, _session.readAiContext())) {
      return;
    }
    if (_aiService!.cachedCompletions(context).firstOrNull case final cached?) {
      _aiTimer?.cancel();
      _update(() => _aiCandidate = cached);
    }
  }

  /// The validated AI suffix, or a whole next command on an empty prompt, drawn after the cursor as ghost text.
  String? get _ghost {
    final candidate = _aiCandidate, expected = _aiCompletionContext;
    if (candidate == null ||
        expected == null ||
        !(_ghostFromHistory ? _ghostEligible(expected) : _completionEligible(expected)) ||
        !sameTerminalAiContext(expected, _session.readAiContext())) {
      return null;
    }
    return candidate.substring(expected.draft!.length);
  }

  /// The cached AI candidates the shown ghost can switch between; empty for a history ghost.
  List<String> get _aiAlternatives {
    final service = _aiService;
    if (service == null || _ghostFromHistory || _aiCandidate == null) return const [];
    return service.cachedCompletions(_session.readAiContext());
  }

  /// Shows the next or previous cached candidate in rank order, wrapping; false leaves the key to the shell.
  bool _cycleAiCandidate(int step) {
    if (_ghost == null) return false;
    final alternatives = _aiAlternatives;
    if (alternatives.length < 2) return false;
    final index = alternatives.indexOf(_aiCandidate!);
    final next = alternatives[((index < 0 ? 0 : index) + step) % alternatives.length];
    _update(() => _aiCandidate = next);
    return true;
  }

  Future<void> _acceptGhost(String suffix) async {
    final expected = _aiCompletionContext!;
    if (!_ghostFromHistory) _aiService?.recordCompletionAccepted();
    _update(_cancelAiCompletion);
    await _session.acceptAiDraft(expected, suffix, suffix: true);
  }

  /// Takes only the next word of the ghost; the rest returns from history or the completion cache.
  Future<void> _acceptGhostWord(String suffix) async {
    final word = RegExp(r'^\s*\S+').firstMatch(suffix)?.group(0) ?? suffix;
    if (word.length == suffix.length) return _acceptGhost(suffix);
    final expected = _aiCompletionContext!;
    _update(_cancelAiCompletion);
    await _session.acceptAiDraft(expected, word, suffix: true);
  }

  Widget _ghostText() => ValueListenableBuilder<Rect?>(
    valueListenable: _completionCursor,
    builder: (context, cursor, _) {
      final suffix = _ghost;
      if (cursor == null || suffix == null) return const SizedBox.shrink();
      final settings = ref.read(settingsProvider);
      final block =
          _terminal.cursorVisibleMode &&
          (_terminal.applicationCursorType ??
                  switch (settings.get(SettingKeys.cursorShape)) {
                    CursorShape.block => TerminalCursorType.block,
                    _ => null,
                  }) ==
              TerminalCursorType.block;
      final first = String.fromCharCodes(suffix.runes.take(1));
      final alternatives = _aiAlternatives, position = alternatives.indexOf(_aiCandidate!) + 1;
      final color = Theme.of(context).colorScheme.onSurfaceVariant, fontSize = _liveFontSize ?? settings.fontSize;
      final ghost = Text.rich(
        TextSpan(
          children: [
            // A focused block cursor covers its cell; like the terminal, text there takes the background color.
            TextSpan(
              text: first,
              style: block ? TextStyle(color: TerminalPalette.of(Theme.of(context)).background) : null,
            ),
            TextSpan(text: suffix.substring(first.length)),
            // Which of the model's candidates shows: a small AI mark with the position at its lower right.
            if (alternatives.length > 1 && position > 0)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: EdgeInsets.only(left: fontSize * .4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Icon(AppIcons.auto_awesome_outlined, size: fontSize * .7, color: color),
                      Text(
                        '$position/${alternatives.length}',
                        key: const ValueKey('terminal-ai-candidate-position'),
                        style: TextStyle(fontSize: fontSize * .5, height: 1, color: color),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        key: const ValueKey('terminal-ai-ghost'),
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.clip,
        style: TextStyle(
          fontFamily: settings.terminalFontFamily ?? AppFonts.mono,
          fontFamilyFallback: AppFonts.monoFallback,
          fontSize: fontSize,
          height: 1.2,
          color: color.withValues(alpha: .6),
        ),
      );
      return Positioned(
        left: cursor.left,
        top: cursor.top,
        right: 0,
        height: cursor.height,
        child: widget.compact
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => unawaited(_acceptGhost(suffix)),
                child: ghost,
              )
            : IgnorePointer(child: ghost),
      );
    },
  );

  /// The last command in this shell generation failed (by OSC 133 D nonzero exit code, or clear error output on a
  /// recognized prompt without shell integration) and can be sent to the inline fix task.
  bool get _fixAvailable {
    final context = _session.readAiContext(), last = _session._aiHistory.lastOrNull;
    return context.ready &&
        context.draft?.isEmpty == true &&
        last != null &&
        last.generation == context.generation &&
        terminalAiEntryFailed(last, semantic: context.prompt == TerminalAiPrompt.semantic) &&
        boundedTerminalAiHistory([last]).isNotEmpty;
  }

  bool get _canOpenInlineAi {
    final context = _session.readAiContext();
    return _session._aiTask == null &&
        widget.active &&
        widget.visible &&
        _applicationActive &&
        (_focus.hasFocus || _inlineAiOpen) &&
        !_searching &&
        !_composerOpen &&
        !_historyOpen &&
        context.ready &&
        _terminalCompositionReady &&
        (_aiService?.canGenerate(context) ?? false);
  }

  /// A small AI badge rides above the cursor so it belongs to the line being typed, not the pane corner.
  /// While a task runs it becomes the task's auto toggle and stop button.
  Widget _inlineAiBadge(BoxConstraints box) => ValueListenableBuilder<Rect?>(
    valueListenable: _completionCursor,
    builder: (context, cursor, _) {
      final task = _session._aiTask;
      if (cursor == null || task == null && (!_canOpenInlineAi || _inlineAiOpen)) return const SizedBox.shrink();
      final l = AppLocalizations.of(context), scheme = Theme.of(context).colorScheme;
      final handoff = widget.onAskAgent != null && _session._aiHandoff != null;
      const size = 20.0, gap = 2.0;
      final width = size * ((task == null ? 1 : 2) + (handoff ? 1 : 0));
      final left = min(max(cursor.right + gap, gap), max(gap, box.maxWidth - width - gap));
      final above = cursor.top - size - gap;
      final top = min(above >= gap ? above : cursor.bottom + gap, max(gap, box.maxHeight - size - gap));
      Widget button(Key key, String tooltip, Color color, VoidCallback onPressed, Widget icon) => Tooltip(
        message: tooltip,
        child: IconButton(
          key: key,
          onPressed: onPressed,
          padding: EdgeInsets.zero,
          style: IconButton.styleFrom(
            minimumSize: const Size.square(size),
            fixedSize: const Size.square(size),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            backgroundColor: scheme.surfaceContainerHigh.withValues(alpha: .92),
            foregroundColor: color,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Radii.control)),
          ),
          icon: icon,
        ),
      );
      final airy = button(
        const ValueKey('terminal-ai-handoff'),
        l.terminalAiHandoff,
        scheme.primary,
        _handoffToAiry,
        Icon(AppIcons.forum_outlined, size: 12),
      );
      final Widget child;
      if (task == null) {
        final fix = _fixAvailable;
        final highlighted =
            terminalInputIntent(_session.readAiContext().draft ?? '') == TerminalInputIntent.naturalLanguage;
        final toggle = button(
          const ValueKey('terminal-ai-toggle'),
          fix ? l.terminalAiFix : l.terminalAiGenerate,
          fix
              ? scheme.error
              : highlighted
              ? scheme.primary
              : scheme.onSurfaceVariant,
          _showInlineAi,
          Icon(fix ? AppIcons.build_outlined : AppIcons.auto_awesome_outlined, size: 12),
        );
        child = handoff ? Row(children: [toggle, airy]) : toggle;
      } else {
        child = Row(
          children: [
            button(
              const ValueKey('terminal-ai-auto'),
              l.terminalAiAuto,
              task.auto ? scheme.primary : scheme.onSurfaceVariant,
              () => _session._setAiTaskAuto(!task.auto),
              Icon(task.auto ? AppIcons.fast_forward : AppIcons.fast_forward_outlined, size: 12),
            ),
            if (handoff) airy,
            button(
              const ValueKey('terminal-ai-stop'),
              l.stop,
              scheme.primary,
              () => _session._stopAiTask(restore: true),
              Stack(
                alignment: Alignment.center,
                children: [
                  if (task.thinking)
                    const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.5)),
                  const Icon(AppIcons.stop, size: 10),
                ],
              ),
            ),
          ],
        );
      }
      return Positioned(left: left, top: top, width: width, height: size, child: child);
    },
  );

  /// Below the line being typed in the upper half, above its badge in the lower one.
  Widget _inlineAiNote(BoxConstraints box) => ValueListenableBuilder<Rect?>(
    valueListenable: _completionCursor,
    builder: (context, cursor, _) {
      final note = _session._aiNote;
      if (cursor == null || note == null) return const SizedBox.shrink();
      final width = min(InlineAiPopupSize.width, max(0.0, box.maxWidth - Space.sm * 2));
      final below = cursor.bottom < box.maxHeight / 2;
      const badge = 24.0;
      return Positioned(
        left: cursor.left.clamp(Space.sm, max(Space.sm, box.maxWidth - width - Space.sm)),
        top: below ? cursor.bottom + Space.xs : null,
        bottom: below ? null : box.maxHeight - cursor.top + badge,
        width: width,
        child: IgnorePointer(
          child: Align(
            alignment: below ? Alignment.topLeft : Alignment.bottomLeft,
            heightFactor: 1,
            child: PopupSurface(
              key: const ValueKey('terminal-ai-note'),
              radius: Radii.panel,
              padding: const EdgeInsets.all(Space.sm),
              child: Text(note, maxLines: 8, overflow: TextOverflow.ellipsis),
            ),
          ),
        ),
      );
    },
  );

  /// A failed command gets fixed and a typed draft becomes the request; an empty prompt asks for one.
  void _showInlineAi() {
    if (!_canOpenInlineAi) return;
    _cancelAiCompletion();
    final draft = _session.readAiContext().draft!;
    if (_fixAvailable) return _startInlineAi(AppLocalizations.of(context).terminalAiFix);
    if (draft.trim().isNotEmpty) return _startInlineAi(draft);
    _update(() {
      _historyOpen = _composerOpen = false;
      _inlineAiOpen = true;
    });
  }

  /// Stops a running task and puts its request, commands and last note into Airy's composer, unsent.
  void _handoffToAiry() {
    final ask = widget.onAskAgent, handoff = _session._aiHandoff;
    if (ask == null || handoff == null) return;
    if (_session._aiTask != null) _session._stopAiTask(restore: true);
    _session._lastAiHandoff = null;
    final reply = handoff.reply;
    ask(
      [
        AppLocalizations.of(context).terminalAiHandoffGoal(handoff.instruction),
        for (final command in handoff.executed) '\$ $command',
        if (reply != null && reply.isNotEmpty) '✦ $reply',
      ].join('\n'),
    );
    _update(() {});
  }

  void _startInlineAi(String instruction) {
    final l = AppLocalizations.of(context);
    final settings = ref.read(settingsProvider);
    unawaited(
      _session._startAiTask(
        _aiService!,
        instruction,
        (failure) => _failureText(l, failure),
        maxSteps: settings.get(SettingKeys.aiTaskSteps),
        style: settings.get(SettingKeys.aiTextStyle),
        streamOutput: settings.get(SettingKeys.aiStreamOutput),
      ),
    );
  }

  void _closeInlineAi() {
    if (!mounted) return;
    _update(() => _inlineAiOpen = false);
    if (widget.active && widget.visible) _focus.requestFocus();
    _scheduleAi();
  }

  Widget _inlineAiOverlay() => Positioned.fill(
    child: LayoutBuilder(
      builder: (context, box) {
        final width = min(InlineAiPopupSize.width, max(0.0, box.maxWidth - Space.sm * 2));
        final cursor = _completionCursor.value;
        final below = cursor == null || cursor.bottom < box.maxHeight / 2;
        return Stack(
          children: [
            Positioned(
              left: (cursor?.left ?? Space.sm).clamp(Space.sm, max(Space.sm, box.maxWidth - width - Space.sm)),
              top: below ? cursor?.bottom ?? Space.sm : null,
              bottom: below ? null : box.maxHeight - cursor.top,
              width: width,
              child: Entrance(
                offset: Offset.zero,
                child: _InlineAiComposer(
                  onSubmit: (instruction) {
                    if (_canOpenInlineAi) _startInlineAi(instruction);
                    _closeInlineAi();
                  },
                  onClose: _closeInlineAi,
                  onHandoff: widget.onAskAgent == null
                      ? null
                      : (instruction) {
                          _closeInlineAi();
                          widget.onAskAgent!(instruction.trim());
                        },
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}

String _failureText(AppLocalizations l, TerminalAiFailure failure) => switch (failure.reason) {
  TerminalAiFailureReason.timeout => l.terminalAiFailedTimeout,
  TerminalAiFailureReason.network => l.terminalAiFailedNetwork,
  TerminalAiFailureReason.http => l.terminalAiFailedHttp(failure.statusCode ?? 0),
  TerminalAiFailureReason.invalid => l.terminalAiFailedInvalid,
  _ => l.terminalAiFailed,
};

class _InlineAiComposer extends StatefulWidget {
  const _InlineAiComposer({required this.onSubmit, required this.onClose, this.onHandoff});
  final ValueChanged<String> onSubmit;
  final VoidCallback onClose;

  /// Sends the typed request to Airy instead of starting an inline task.
  final ValueChanged<String>? onHandoff;
  @override
  State<_InlineAiComposer> createState() => _InlineAiComposerState();
}

class _InlineAiComposerState extends State<_InlineAiComposer> {
  final _instruction = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent || !_instruction.value.composing.isCollapsed) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onClose();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (HardwareKeyboard.instance.isShiftPressed) return KeyEventResult.ignored;
      if (_instruction.text.trim().isNotEmpty) widget.onSubmit(_instruction.text);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _instruction.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TapRegion(
    onTapOutside: (_) => widget.onClose(),
    child: Focus(
      onKeyEvent: _onKey,
      child: PopupSurface(
        key: const ValueKey('terminal-ai-composer'),
        radius: Radii.panel,
        padding: const EdgeInsets.all(Space.sm),
        child: TextField(
          key: const ValueKey('terminal-ai-instruction'),
          controller: _instruction,
          focusNode: _focus,
          minLines: 1,
          maxLines: 3,
          maxLength: 2048,
          decoration: InputDecoration(
            isDense: true,
            hintText: AppLocalizations.of(context).terminalAiInstruction,
            counterText: '',
            suffixIcon: widget.onHandoff == null
                ? null
                : ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _instruction,
                    builder: (context, value, _) => IconButton(
                      key: const ValueKey('terminal-ai-composer-handoff'),
                      tooltip: AppLocalizations.of(context).terminalAiHandoff,
                      visualDensity: VisualDensity.compact,
                      iconSize: 16,
                      onPressed: value.text.trim().isEmpty ? null : () => widget.onHandoff!(value.text),
                      icon: Icon(AppIcons.forum_outlined),
                    ),
                  ),
          ),
        ),
      ),
    ),
  );
}
