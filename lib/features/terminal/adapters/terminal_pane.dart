part of 'terminal_session.dart';

/// An entry the owner adds to the pane's context menu, such as splitting.
class PaneAction {
  const PaneAction(this.label, this.icon, this.run);

  final String label;
  final IconData icon;
  final VoidCallback run;
}

class TerminalPane extends ConsumerStatefulWidget {
  const TerminalPane(
    this.session, {
    super.key,
    required this.active,
    this.visible = true,
    this.compact = false,
    this.onKeyEvent,
    this.onQuickBarKeyEvent,
    this.onAskAgent,
    this.onAttachToAgent,
    this.onOpenSnippets,
    this.onAddSnippet,
    this.focusNode,
    this.actions = const [],
  });

  final TerminalSession session;
  final bool active;
  final bool visible;

  /// True in mobile / compact workspace mode: shows the touch key bar and enables pinch-to-zoom.
  final bool compact;

  /// Sees keys before the terminal does, so application shortcuts are not sent to the shell.
  final FocusOnKeyEventCallback? onKeyEvent;
  final FocusOnKeyEventCallback? onQuickBarKeyEvent;
  final ValueChanged<String>? onAskAgent;

  /// Puts the selection, or the visible screen, into Airy's draft as an attachment; never sends it.
  final void Function(String name, String text)? onAttachToAgent;
  final VoidCallback? onOpenSnippets;
  final void Function(BuildContext, String)? onAddSnippet;

  /// Lets the owner move focus between panes; the pane makes its own when none is given.
  final FocusNode? focusNode;
  final List<PaneAction> actions;

  @override
  ConsumerState<TerminalPane> createState() => _TerminalPaneState();
}

class _TerminalPaneState extends ConsumerState<TerminalPane> with WidgetsBindingObserver {
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  late final _controller = PinnedDragController(() => _terminal.buffer);
  final _view = GlobalKey<TerminalViewState>();
  final _scroll = ScrollController();
  final _terminalOwnsBackground = ValueNotifier<bool>(false);
  final _completionCursor = ValueNotifier<Rect?>(null);
  final _completionSurface = GlobalKey();
  Offset? _completionPosition;
  // A touch held in place: xterm selects the word under it, dragging on selects by character, and lifting the
  // finger opens the terminal menu.
  Timer? _touchHold;
  int? _touchPointer;
  Offset? _touchStart;
  var _touchHeld = false, _touchDragged = false;
  Rect? _imeRect;
  var _imeRectScheduled = false;
  var _searching = false;
  var _candidateMode = false;
  CommandCompletionRequest? _candidateRequest;
  var _candidateIndex = 0;
  String? _candidateText;
  final _candidateScroll = ScrollController();
  CommandCompletionRequest? _dismissedCandidateRequest;
  int _candidateBrowseDepth = 0;
  var _candidatePreselect = false;
  Offset? _candidatePointer;
  var _candidateTranslationsScheduled = false;
  CompletionTranslations? _candidateTranslations;
  CancellationToken? _candidateTranslationCancel;
  Set<String> _candidateTranslationOriginals = const {};
  String? _candidateTranslationLocale;
  var _historyOpen = false, _historyPinned = false, _composerOpen = false;
  Offset? _historyOffset;
  Size? _historySize;
  var _historyQuery = '';
  int? _composerGeneration;
  TerminalAiService? _aiService;
  StreamSubscription<void>? _aiChanges;
  Timer? _aiTimer;
  CancellationToken? _aiCompletionCancel;

  /// The completion request on its way to the model, which may outlive the draft it was made for.
  ({TerminalAiContext context, CancellationToken cancel})? _aiRunning;

  /// The command boundary whose prediction Esc dismissed.
  int? _dismissedPrediction;
  TerminalAiContext? _aiCompletionContext;
  (bool, bool, bool, (bool, bool)?, bool, String?)? _aiPresentation;
  String? _aiCandidate;

  /// The ghost came from local history rather than the model; it needs no AI permission and counts no acceptance.
  var _ghostFromHistory = false;
  bool? _aiLastCompositionReady;
  bool _inlineAiOpen = false, _aiScheduled = false, _aiFrameListening = false, _applicationActive = true;
  late final VoidCallback _aiFrameCallback = _aiFrame;
  var _touchCtrl = TouchModifierState.off;
  var _touchAlt = TouchModifierState.off;
  var _touchShift = TouchModifierState.off;
  double? _pinchBaseFontSize;
  double? _liveFontSize;
  Timer? _copyNoticeTimer;
  var _copyNoticeVisible = false;
  String? _copiedSelection;

  TerminalSession get _session => widget.session;
  Terminal get _terminal => _session._terminal;

  // The assistance extension lives outside the State subclass and may not call the protected setState.
  void _update(VoidCallback change) => setState(change);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.commandAssistance.addListener(_scheduleAi);
    _session._directory.changes.addListener(_scheduleAi);
    _focus.addListener(_scheduleAi);
    // A new prompt moves the cursor without changing command assistance; prediction starts there.
    _completionCursor.addListener(_scheduleAi);
    _session.addListener(_scheduleAi);
    _session.addListener(_focusWhenConnected);
    _terminal.addListener(_scheduleImeRect);
    _terminal.addListener(_backgroundChanged);
    _scroll.addListener(_scheduleImeRect);
    _candidateScroll.addListener(_scheduleCandidateTranslations);
    _focus.addListener(_scheduleImeRect);
    _focus.addListener(_assistanceFocusChanged);
    _session._terminal.onTyped = _typedWithTouchModifiers;
    _markViewed();
    // A pane can be rebuilt (moved into a split, a tab restored): only a session that never ran dials by itself.
    if (_session.status == SessionStatus.idle && _session.autoConnect) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _connect();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _session.zmodemNotice = AppLocalizations.of(context).zmodemUnsupported;
  }

  @override
  void didUpdateWidget(TerminalPane old) {
    super.didUpdateWidget(old);
    _session.zmodemNotice = AppLocalizations.of(context).zmodemUnsupported;
    _scheduleImeRect();
    _scheduleCandidateTranslations();
    if (!widget.active || !widget.visible) {
      if (!_historyPinned) _historyOpen = false;
      _composerOpen = false;
      _inlineAiOpen = false;
      _cancelAiCompletion();
    }
    _scheduleAi();
    if (widget.active != old.active) _markViewed();
    if (widget.active && !old.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && !_searching && !_composerOpen && !_inlineAiOpen) _focus.requestFocus();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _applicationActive = state == AppLifecycleState.resumed;
    if (!_applicationActive) {
      _cancelAiCompletion();
      if (mounted) setState(() => _inlineAiOpen = false);
    }
    _scheduleAi();
  }

  /// Clearing the unread mark rebuilds the tab bar, so it waits until this build is over.
  void _markViewed() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) _session.viewed = widget.active;
  });

  Future<void> _connect() => _session.connect(DialogPrompts(context));

  /// The saved hop whose server offered only legacy algorithms, while it does not allow them yet.
  Host? _legacyHop() {
    final e = _session.error;
    if (e == null || e.kind != ConnectFailure.algorithms || e.detail.isEmpty) return null;
    return ref.read(hostsProvider).where((h) => h.id.value == e.detail && !h.legacy).firstOrNull;
  }

  Future<void> _allowLegacy(Host host) async {
    final messenger = ScaffoldMessenger.maybeOf(context), l = AppLocalizations.of(context);
    try {
      await ref.read(hostsProvider.notifier).setHostLegacy(host.id, true);
    } on Object {
      messenger?.showSnackBar(SnackBar(content: Text(l.errHostSave)));
      return;
    }
    if (mounted) await _connect();
  }

  void _focusWhenConnected() {
    if (widget.active &&
        !_searching &&
        !_historyOpen &&
        !_composerOpen &&
        !_inlineAiOpen &&
        _session.status == SessionStatus.connected) {
      // Connection and progress notifications must not interrupt editing in Airy or another field.
      if (primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null) return;
      _focus.requestFocus();
    }
  }

  void _backgroundChanged() {
    _terminalOwnsBackground.value = _terminal.backgroundColorOverride != null || _terminal.reverseDisplayMode;
  }

  void _assistanceFocusChanged() {
    _scheduleCandidateTranslations();
    if (mounted) {
      setState(() {
        _candidateMode = false;
        _candidateRequest = null;
      });
    }
  }

  /// xterm2 never sends the composing rect, so Windows puts the IME candidate window at the window corner.
  /// Its editable transform is the identity, so the cursor's global rect is what the engine expects.
  void _scheduleImeRect() {
    if (_imeRectScheduled) return;
    _imeRectScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _imeRectScheduled = false;
      final view = _view.currentState;
      if (!mounted || view == null) return;
      final box = context.findRenderObject();
      final render = view.renderTerminal;
      final rect = MatrixUtils.transformRect(render.getTransformTo(null), view.cursorRect);
      if (box is RenderBox && box.hasSize) {
        final local = Rect.fromPoints(box.globalToLocal(rect.topLeft), box.globalToLocal(rect.bottomRight));
        final visible =
            local.right > 0 && local.left <= box.size.width && local.bottom > 0 && local.top < box.size.height;
        _completionCursor.value = visible ? local : null;
      }
      if (!_focus.hasFocus) return;
      if (rect == _imeRect) return;
      _imeRect = rect;
      SystemChannels.textInput.invokeMethod<void>('TextInput.setMarkedTextRect', {
        'x': rect.left,
        'y': rect.top,
        'width': rect.width,
        'height': rect.height,
      });
      final scale = View.of(context).devicePixelRatio;
      ImeCaret.moveTo(Rect.fromLTRB(rect.left * scale, rect.top * scale, rect.right * scale, rect.bottom * scale));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _touchHold?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _session.commandAssistance.removeListener(_scheduleAi);
    _session._directory.changes.removeListener(_scheduleAi);
    _focus.removeListener(_scheduleAi);
    _session.removeListener(_scheduleAi);
    _aiChanges?.cancel();
    _cancelAiCompletion();
    _stopAiFrames();
    _terminal.removeListener(_scheduleImeRect);
    _terminal.removeListener(_backgroundChanged);
    if (_session._terminal.onTyped == _typedWithTouchModifiers) _session._terminal.onTyped = null;
    _terminalOwnsBackground.dispose();
    _completionCursor.dispose();
    _scroll.removeListener(_scheduleImeRect);
    _focus.removeListener(_scheduleImeRect);
    _focus.removeListener(_assistanceFocusChanged);
    _session.removeListener(_focusWhenConnected);
    _session.viewed = false;
    _cancelCandidateTranslations();
    _copyNoticeTimer?.cancel();
    _candidateScroll.removeListener(_scheduleCandidateTranslations);
    _candidateScroll.dispose();
    _controller.dispose();
    _scroll.dispose();
    if (widget.focusNode == null) _focus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final shortcuts = ref.read(settingsProvider).shortcuts;
    // Esc stops an inline task; Ctrl+C stops it and still reaches the shell. Typing simply takes over.
    if (event is KeyDownEvent && _session._aiTask != null) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _session._stopAiTask(restore: true);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyC && keys.isControlPressed) _session._stopAiTask();
    }
    if (event is KeyDownEvent &&
        _canOpenInlineAi &&
        AppShortcuts.matches(shortcuts, AppShortcutAction.inlineGenerate, event)) {
      _showInlineAi();
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape && _historyOpen) {
      _closeHistory();
      return KeyEventResult.handled;
    }
    final assistance = _assistanceKey(event);
    if (assistance != null) return assistance;
    if (event is KeyDownEvent) {
      if (AppShortcuts.matches(shortcuts, AppShortcutAction.terminalSearch, event)) {
        setState(() => _searching = true);
        return KeyEventResult.handled;
      }
      if (AppShortcuts.matches(shortcuts, AppShortcutAction.terminalCopy, event)) {
        _copy();
        return KeyEventResult.handled;
      }
      if (AppShortcuts.matches(shortcuts, AppShortcutAction.terminalPaste, event)) {
        unawaited(_paste());
        return KeyEventResult.handled;
      }
    }
    // xterm2 copies on Ctrl+C while text is selected; docs/UI.md §6 always passes it to the shell.
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyC &&
        keys.isControlPressed &&
        !keys.isShiftPressed &&
        !keys.isAltPressed) {
      _controller.clearSelection();
    }
    if (widget.compact &&
        event is KeyDownEvent &&
        _touchArmed &&
        event.character != null &&
        event.character!.isNotEmpty) {
      _sendTouchSequence(event.character!);
      return KeyEventResult.handled;
    }
    if (node.hasPrimaryFocus &&
        widget.active &&
        widget.visible &&
        !_searching &&
        !_historyOpen &&
        !_composerOpen &&
        !_inlineAiOpen &&
        !_candidateMode) {
      final quickBar = widget.onQuickBarKeyEvent?.call(node, event) ?? KeyEventResult.ignored;
      if (quickBar == KeyEventResult.handled) return quickBar;
    }
    return widget.onKeyEvent?.call(node, event) ?? KeyEventResult.ignored;
  }

  bool get _touchArmed =>
      _touchCtrl != TouchModifierState.off ||
      _touchAlt != TouchModifierState.off ||
      _touchShift != TouchModifierState.off;

  /// Soft keyboards commit characters instead of sending key events, so the key bar's modifiers apply here too.
  bool _typedWithTouchModifiers(String text) {
    if (!mounted || !widget.compact || !_touchArmed) return false;
    if (text.runes.length != 1 || text.codeUnitAt(0) < 0x20) return false;
    _sendTouchSequence(text);
    return true;
  }

  void _toggleTouchShift() => setState(() {
    _touchShift = _touchShift == TouchModifierState.off ? TouchModifierState.oneshot : TouchModifierState.off;
  });

  void _lockTouchShift() => setState(() {
    _touchShift = _touchShift == TouchModifierState.locked ? TouchModifierState.off : TouchModifierState.locked;
  });

  void _toggleTouchCtrl() => setState(() {
    _touchCtrl = _touchCtrl == TouchModifierState.off ? TouchModifierState.oneshot : TouchModifierState.off;
  });

  void _lockTouchCtrl() => setState(() {
    _touchCtrl = _touchCtrl == TouchModifierState.locked ? TouchModifierState.off : TouchModifierState.locked;
  });

  void _toggleTouchAlt() => setState(() {
    _touchAlt = _touchAlt == TouchModifierState.off ? TouchModifierState.oneshot : TouchModifierState.off;
  });

  void _lockTouchAlt() => setState(() {
    _touchAlt = _touchAlt == TouchModifierState.locked ? TouchModifierState.off : TouchModifierState.locked;
  });

  void _sendTouchSequence(String raw) {
    final ctrl = _touchCtrl != TouchModifierState.off;
    final alt = _touchAlt != TouchModifierState.off;
    final shift = _touchShift != TouchModifierState.off;
    final plain = !ctrl && !alt && !shift;
    if (raw == '\x1b' && plain && _session._aiTask != null) return _session._stopAiTask(restore: true);
    if (plain) {
      final ghost = raw == '\x1b[C' ? _ghost : null;
      if (ghost != null) {
        unawaited(_acceptGhost(ghost));
        return;
      }
      if (raw == '\x7f' && _session.undoAcceptedCommand()) return;
      final state = _session.commandAssistance.value;
      if (_popupAvailable(state)) {
        _syncCandidateSelection(state);
        if (raw == '\x1b') {
          _cancelAiCompletion();
          setState(() {
            _dismissedCandidateRequest = state.request;
            _candidateMode = false;
          });
          return;
        }
        if (raw == '\t' && _candidateMode && state.request != null && state.candidates.isNotEmpty) {
          final candidate = state.candidates[_candidateIndex.clamp(0, state.candidates.length - 1)];
          unawaited(_session.acceptCommand(state.request!, candidate.text));
          return;
        }
        if ((raw == '\x1b[A' || raw == '\x1b[B') && state.candidates.isNotEmpty) {
          final next = _stepCandidate(raw == '\x1b[B', state);
          if (next == null) {
            _showHistory(null, state.request?.text ?? '');
            return;
          }
          setState(() {
            _candidateIndex = next;
            _candidateText = state.candidates[_candidateIndex].identity;
            _candidateMode = true;
          });
          _scrollCandidateIntoView();
          return;
        }
      }
    }
    final text = applyTouchModifiers(raw, ctrl: ctrl, alt: alt, shift: shift);
    _terminal.textInput(text);
    const oneshot = TouchModifierState.oneshot;
    if (_touchCtrl == oneshot || _touchAlt == oneshot || _touchShift == oneshot) {
      setState(() {
        if (_touchCtrl == oneshot) _touchCtrl = TouchModifierState.off;
        if (_touchAlt == oneshot) _touchAlt = TouchModifierState.off;
        if (_touchShift == oneshot) _touchShift = TouchModifierState.off;
      });
    }
  }

  String? get _selectedText {
    final range = _controller.selection;
    return range == null ? null : _terminal.buffer.getText(range);
  }

  Future<void> _copyText(String text, {bool selection = false}) async {
    if (text.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } on Object {
      return;
    }
    if (mounted) _showCopyNotice(selection && widget.onAddSnippet != null ? text : null);
  }

  void _showCopyNotice(String? selection) {
    _copyNoticeTimer?.cancel();
    setState(() {
      _copyNoticeVisible = true;
      _copiedSelection = selection;
    });
    _copyNoticeTimer = Timer(
      selection == null ? const Duration(milliseconds: 1400) : const Duration(seconds: 4),
      _hideCopyNotice,
    );
  }

  void _hideCopyNotice() {
    _copyNoticeTimer?.cancel();
    setState(() {
      _copyNoticeVisible = false;
      _copiedSelection = null;
    });
  }

  void _addSnippet(String text) {
    _hideCopyNotice();
    widget.onAddSnippet?.call(context, text);
  }

  Future<void> _copy() async {
    final text = _selectedText;
    if (text != null && text.isNotEmpty) {
      await _copyText(text, selection: true);
    }
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.isEmpty || !mounted) return;
    await _session.insert(
      text,
      confirmMultiline: ref.read(settingsProvider).get(SettingKeys.confirmPaste),
      confirm: (preview) => confirmTerminalInsert(context, preview),
    );
    if (mounted && widget.active && !_searching && !_composerOpen && !_inlineAiOpen) {
      _focus.requestFocus();
      _scheduleAi();
    }
  }

  void _selectAll() {
    final buffer = _terminal.buffer;
    _controller.setSelection(
      buffer.createAnchorFromOffset(const CellOffset(0, 0)),
      buffer.createAnchorFromOffset(CellOffset(_terminal.viewWidth, buffer.height - 1)),
    );
  }

  /// The http(s) link under [cell], joining soft-wrapped rows so a long link is found whole.
  String? _linkAt(CellOffset cell) {
    final lines = _terminal.buffer.lines;
    if (cell.y < 0 || cell.y >= lines.length) return null;
    var first = cell.y, last = cell.y;
    while (first > 0 && lines[first].isWrapped) {
      first--;
    }
    while (last + 1 < lines.length && lines[last + 1].isWrapped) {
      last++;
    }
    final text = StringBuffer();
    int? index;
    for (var y = first; y <= last; y++) {
      final line = lines[y];
      for (var x = 0; x < line.length; x++) {
        if (y == cell.y && x == cell.x) index = text.length;
        if (line.getWidth(x) == 0) continue;
        final cp = line.getCodePoint(x);
        text.write(String.fromCharCode(cp == 0 ? 0x20 : cp));
      }
    }
    return index == null ? null : linkAt(text.toString(), index);
  }

  void _onTapUp(TapUpDetails _, CellOffset cell) {
    if (!HardwareKeyboard.instance.isControlPressed && !HardwareKeyboard.instance.isMetaPressed) {
      return;
    }
    final link = _linkAt(cell);
    if (link != null) openExternal(link);
  }

  Future<void> _onSecondaryTapUp(TapUpDetails details, CellOffset cell) async {
    if (ref.read(settingsProvider).get(SettingKeys.rightClick) == RightClick.paste &&
        !HardwareKeyboard.instance.isShiftPressed) {
      return _paste();
    }
    return _showTerminalMenu(details.globalPosition, cell: cell);
  }

  void _onTouchDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch) return;
    if (_touchPointer != null) {
      // A second finger is a pinch, not a hold.
      _touchHold?.cancel();
      _touchHeld = false;
      _controller.release();
      return;
    }
    _touchPointer = event.pointer;
    _touchStart = event.position;
    _touchHeld = _touchDragged = false;
    _touchHold = Timer(kLongPressTimeout, () {
      _touchHeld = true;
      final render = _view.currentState?.renderTerminal;
      if (render != null) _controller.hold(render.getCellOffset(render.globalToLocal(_touchStart!)));
      if (ref.read(settingsProvider).get(SettingKeys.mobileHaptics)) unawaited(HapticFeedback.selectionClick());
    });
  }

  void _onTouchMove(PointerMoveEvent event) {
    if (event.pointer != _touchPointer) return;
    // A finger never rests quite still, so the word stays selected until it clearly moves.
    if (!_touchDragged && (event.position - _touchStart!).distance <= kTouchSlop) return;
    _touchDragged = true;
    if (!_touchHeld) {
      _touchHold?.cancel();
      return;
    }
    final render = _view.currentState?.renderTerminal;
    if (render != null) _controller.extendHold(render.getCellOffset(render.globalToLocal(event.position)));
  }

  /// Ends the tracked touch; true when it was held long enough to open the menu.
  bool _endTouch(PointerEvent event) {
    if (event.pointer != _touchPointer) return false;
    final held = _touchHeld;
    _touchHold?.cancel();
    _touchPointer = _touchStart = null;
    _touchHeld = false;
    return held;
  }

  /// A long press on a touch screen gets only the clipboard items; the rest stay on the key bar and right click.
  Future<void> _showTerminalMenu(Offset globalPosition, {CellOffset? cell, bool touch = false}) async {
    if (cell == null) {
      final render = _view.currentState?.renderTerminal;
      if (render != null) cell = render.getCellOffset(render.globalToLocal(globalPosition));
    }
    final l = AppLocalizations.of(context);
    final link = cell == null ? null : _linkAt(cell);
    final selection = _selectedText;
    final hasSelection = selection != null && selection.isNotEmpty;
    AppMenuItem<VoidCallback> item(String label, IconData icon, VoidCallback run, {bool enabled = true}) =>
        AppMenuItem(value: run, label: label, icon: icon, enabled: enabled);
    final run = await showAppMenu<VoidCallback>(
      context: context,
      anchor: anchorAt(globalPosition),
      items: [
        if (link != null) ...[
          item(
            l.openLink,
            AppIcons.open_in_new,
            () => isMobilePlatform ? MobilePlatform.openUrl(link) : openExternal(link),
          ),
          item(l.copyLink, AppIcons.link, () => unawaited(_copyText(link))),
          const AppMenuDivider(),
        ],
        item(l.copy, AppIcons.copy_outlined, _copy, enabled: hasSelection),
        if (hasSelection && widget.onAddSnippet != null)
          item(l.addToSnippets, AppIcons.bolt_rounded, () => _addSnippet(selection)),
        item(l.paste, AppIcons.content_paste_outlined, _paste),
        item(l.selectAll, AppIcons.select_all, _selectAll),
        if (!touch) ...[
          item(l.find, AppIcons.search, () => setState(() => _searching = true)),
          if (widget.onAttachToAgent != null)
            item(l.terminalSendToAiry, AppIcons.auto_awesome_outlined, () => _attachToAgent(hasSelection)),
          item(l.commandHistory, AppIcons.history, () => _showHistory(globalPosition)),
          item(l.terminalMultilineInput, AppIcons.edit_note_outlined, _showComposer, enabled: _session.canInsert),
          item(l.clearScreen, AppIcons.clear_all, _terminal.clear),
          if (_session.sshHost != null)
            item(
              _session.shellIntegrated ? l.shellIntegrationRemove : l.shellIntegrationInstall,
              AppIcons.integration_instructions_outlined,
              () => _setShellIntegration(!_session.shellIntegrated),
            ),
          if (widget.actions.isNotEmpty) const AppMenuDivider(),
          for (final a in widget.actions) item(a.label, a.icon, a.run),
        ],
      ],
    );
    run?.call();
  }

  /// At most 200 lines and 32 KiB; sensitive rows become `***` before the user even sees the draft.
  void _attachToAgent(bool selection) {
    final l = AppLocalizations.of(context);
    var text = selection ? _selectedText ?? '' : _session._screenProjection(200, 32768)?.text ?? '';
    var lines = text.split('\n');
    var truncated = false;
    if (lines.length > 200) {
      lines = lines.sublist(lines.length - 200);
      truncated = true;
    }
    text = lines.join('\n');
    while (utf8.encode(text).length > 32768) {
      text = text.substring(text.length ~/ 8);
      truncated = true;
    }
    text = terminalAiRedactSensitiveLines(text).text.trimRight();
    if (text.trim().isEmpty) return;
    final name = selection ? l.terminalAttachmentSelection(_session.title) : l.terminalAttachmentScreen(_session.title);
    widget.onAttachToAgent!(name, truncated ? '$text\n[${l.terminalAttachmentTruncated}]' : text);
  }

  Future<void> _setShellIntegration(bool install) async {
    final messenger = ScaffoldMessenger.maybeOf(context), l = AppLocalizations.of(context);
    final ok = await _session.setShellIntegration(install);
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          !ok
              ? l.shellIntegrationFailed
              : install
              ? l.shellIntegrationInstalled
              : l.shellIntegrationRemoved,
        ),
      ),
    );
  }

  KeywordHighlighter? _highlighter;
  String? _highlighterWords;

  /// Kept while the custom words stay the same, so its row cache survives rebuilds.
  KeywordHighlighter? _keywords(Settings settings) {
    if (!settings.get(SettingKeys.keywordHighlight)) return null;
    final words = settings.get(SettingKeys.highlightKeywords) ?? '';
    if (_highlighter == null || words != _highlighterWords) {
      _highlighter = KeywordHighlighter(custom: words);
      _highlighterWords = words;
    }
    return _highlighter;
  }

  void _closeSearch() {
    setState(() => _searching = false);
    _controller.clearSearchHighlights();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    _scheduleImeRect();
    _bindAiService(ref.watch(terminalAiServiceProvider));
    final l = AppLocalizations.of(context);
    final settings = ref.watch(settingsProvider);
    final rasterize = !Platform.isWindows || ref.watch(runningRendererProvider) != Renderer.skia;
    final copyOnSelect = settings.get(SettingKeys.copyOnSelect);
    final palette = TerminalPalette.of(Theme.of(context));
    final contrast = _terminalPaint(palette, _keywords(settings));
    final imageOpacity =
        ref.watch(backgroundImagesProvider)[BackgroundSlot.terminal] ??
        settings.get<double>(SettingKeys.terminalBackgroundOpacity);
    final imageAvailable =
        widget.visible &&
        imageOpacity > 0 &&
        ref.watch(backgroundImageStoreProvider).file(settings.get(SettingKeys.terminalBackgroundImage)) != null;
    return ListenableBuilder(
      listenable: Listenable.merge([_session, _terminalOwnsBackground]),
      builder: (context, _) {
        final hasImage = imageAvailable && _terminal.backgroundColorOverride == null && !_terminal.reverseDisplayMode;
        final stack = Stack(
          fit: StackFit.expand,
          children: [
            // The image is composed at the chosen opacity here, rather than drawn opaque under a terminal surface
            // that carries the remaining 1 - opacity: while a dock resizes the pane the frozen grid no longer
            // covers all of it, and a strip showing the raw image would flash brighter for a moment. It stays
            // outside the snapshot so the picture keeps covering the viewport instead of sliding with the grid.
            Positioned.fill(
              child: hasImage
                  ? BackgroundImageView(
                      slot: BackgroundSlot.terminal,
                      baseColor: palette.background,
                      opacity: imageOpacity,
                    )
                  : ColoredBox(color: palette.background),
            ),
            Positioned.fill(
              // xterm2 draws every cell on its own; on Impeller a full screen costs tens of milliseconds a frame, so
              // transitions elsewhere see it as a still image.
              child: MotionSnapshot(
                freezeLayout: true,
                rasterize: rasterize,
                child: Listener(
                  onPointerDown: (event) {
                    if (event.kind == PointerDeviceKind.mouse && event.buttons & kPrimaryMouseButton != 0) {
                      _controller.press();
                    }
                    _onTouchDown(event);
                  },
                  onPointerMove: _onTouchMove,
                  onPointerUp: (event) {
                    _controller.release();
                    if (copyOnSelect) unawaited(_copy());
                    if (_endTouch(event)) unawaited(_showTerminalMenu(event.position, touch: true));
                  },
                  onPointerCancel: (event) {
                    _controller.release();
                    _endTouch(event);
                  },
                  child: ScrollConfiguration(
                    behavior: const AppScrollBehavior(gutter: 0),
                    child: TerminalView(
                      _terminal,
                      key: _view,
                      focusNode: _focus,
                      controller: _controller,
                      scrollController: _scroll,
                      onKeyEvent: _onKey,
                      // iOS sends no Backspace key for an empty input field, so the editing text keeps two spaces to delete.
                      deleteDetection: isIosPlatform,
                      // On mobile, screen swipes only scroll the viewport (or send wheel reports when an app opts in);
                      // never simulate Up/Down arrow keys, which cycle shell history inside screen/tmux alt buffers.
                      simulateScroll: !widget.compact,
                      padding: widget.compact
                          ? const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm)
                          : const EdgeInsets.all(Space.sm),
                      theme: _terminalTheme(palette),
                      paintExtension: contrast,
                      // The backdrop already carries the image's transparency; a second veil would tint it twice.
                      backgroundOpacity: hasImage ? 0 : 1,
                      cursorType: switch (settings.get(SettingKeys.cursorShape)) {
                        CursorShape.block => TerminalCursorType.block,
                        CursorShape.underline => TerminalCursorType.underline,
                        CursorShape.bar => TerminalCursorType.verticalBar,
                      },
                      onPaste: _paste,
                      onTapUp: _onTapUp,
                      onSecondaryTapUp: _onSecondaryTapUp,
                      textStyle: TerminalStyle(
                        fontSize: _liveFontSize ?? settings.fontSize,
                        fontFamily: settings.terminalFontFamily ?? AppFonts.mono,
                        fontFamilyFallback: AppFonts.monoFallback,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            _completionOverlay(),
            if (_session.zmodemTransfer case final transfer?)
              Positioned(
                top: Space.sm,
                left: Space.lg,
                right: Space.lg,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Entrance(
                    offset: const Offset(0, -6),
                    child: _ZModemCard(transfer: transfer, onCancel: transfer.running ? _session.cancelZModem : null),
                  ),
                ),
              ),
            if (widget.visible)
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (context, box) => Stack(children: [_ghostText(), _inlineAiNote(box), _inlineAiBadge(box)]),
                ),
              ),
            if (_searching)
              Positioned(
                top: Space.sm,
                left: Space.lg,
                right: Space.lg,
                child: Align(
                  alignment: Alignment.topRight,
                  child: Entrance(
                    offset: const Offset(0, -6),
                    child: _SearchBar(
                      terminal: _terminal,
                      controller: _controller,
                      reveal: _reveal,
                      onClose: _closeSearch,
                    ),
                  ),
                ),
              ),
            if (_session.status != SessionStatus.connected)
              Center(
                child: Entrance(
                  offset: const Offset(0, 6),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(Space.lg),
                      child: switch (_session) {
                        TerminalSession(status: SessionStatus.connecting) => Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                            const SizedBox(width: Space.md),
                            Text(l.connecting),
                          ],
                        ),
                        TerminalSession(reconnectIn: final n?) => Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(_message(l, _session)),
                            const SizedBox(height: Space.sm),
                            Text(l.reconnectingIn(n)),
                            const SizedBox(height: Space.md),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TextButton(onPressed: _session.stopReconnect, child: Text(l.stop)),
                                const SizedBox(width: Space.sm),
                                FilledButton(autofocus: true, onPressed: _connect, child: Text(l.retry)),
                              ],
                            ),
                          ],
                        ),
                        _ => Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            PrivacyText(
                              _session.status == SessionStatus.idle ? _session.targetLabel : _message(l, _session),
                            ),
                            const SizedBox(height: Space.md),
                            if (_legacyHop() case final hop?)
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TextButton(onPressed: _connect, child: Text(l.retry)),
                                  const SizedBox(width: Space.sm),
                                  FilledButton(
                                    autofocus: true,
                                    onPressed: () => _allowLegacy(hop),
                                    child: Text(l.allowLegacyAndRetry(PrivacyScope.mask(context, hop.title))),
                                  ),
                                ],
                              )
                            else
                              FilledButton(
                                autofocus: true,
                                onPressed: _connect,
                                child: Text(_session.status == SessionStatus.idle ? l.connect : l.retry),
                              ),
                          ],
                        ),
                      },
                    ),
                  ),
                ),
              ),
            if (widget.visible) ...[
              if (!_searching &&
                  !_composerOpen &&
                  !_historyOpen &&
                  !_inlineAiOpen &&
                  _session.status == SessionStatus.connected)
                Positioned(
                  top: Space.xs,
                  right: Space.sm,
                  child: IconButton(
                    key: const ValueKey('terminal-multiline-toggle'),
                    tooltip: l.terminalMultilineInput,
                    icon: Icon(AppIcons.edit_note_outlined, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: _showComposer,
                  ),
                ),
              if ((widget.active || _historyPinned) && _historyOpen) _historyOverlay(),
              if (widget.active && _composerOpen) _composerOverlay(),
              if (widget.active && _inlineAiOpen) _inlineAiOverlay(),
              if (_copyNoticeVisible)
                Positioned(
                  top: Space.md,
                  left: Space.md,
                  right: Space.md,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: IgnorePointer(
                      ignoring: _copiedSelection == null,
                      child: Entrance(
                        offset: const Offset(0, -4),
                        duration: Motion.quick,
                        child: _CopyNotice(
                          label: l.linkCopied,
                          onAdd: switch (_copiedSelection) {
                            final text? => () => _addSnippet(text),
                            null => null,
                          },
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        );
        if (!widget.compact) return stack;
        final zoomed = GestureDetector(
          behavior: HitTestBehavior.translucent,
          onScaleStart: (details) {
            if (details.pointerCount >= 2) {
              _pinchBaseFontSize = _liveFontSize ?? settings.fontSize;
            }
          },
          onScaleUpdate: (details) {
            if (details.pointerCount < 2 || _pinchBaseFontSize == null) return;
            final next = (_pinchBaseFontSize! * details.scale).clamp(8.0, 32.0);
            if ((_liveFontSize ?? settings.fontSize) != next) {
              setState(() => _liveFontSize = next);
            }
          },
          onScaleEnd: (_) {
            final finalSize = _liveFontSize;
            _pinchBaseFontSize = null;
            if (finalSize != null) {
              final rounded = finalSize.roundToDouble().clamp(8.0, 32.0);
              setState(() => _liveFontSize = null);
              ref.read(settingsProvider.notifier).set(SettingKeys.fontSize, rounded);
            }
          },
          child: stack,
        );
        return Column(
          children: [
            Expanded(child: zoomed),
            if (_session.status == SessionStatus.connected)
              ListenableBuilder(
                listenable: _session.commandAssistance,
                builder: (context, _) {
                  final candidateState = _session.commandAssistance.value;
                  final ghost = _ghost;
                  final dismissed = identical(_dismissedCandidateRequest, candidateState.request);
                  final visibleCandidates = dismissed || candidateState.request == null
                      ? const <CommandCandidate>[]
                      : candidateState.candidates.take(12).toList();
                  return MobileTerminalKeyBar(
                    ctrl: _touchCtrl,
                    alt: _touchAlt,
                    hapticsEnabled: ref.watch(settingsProvider).get(SettingKeys.mobileHaptics),
                    onToggleCtrl: _toggleTouchCtrl,
                    onLockCtrl: _lockTouchCtrl,
                    onToggleAlt: _toggleTouchAlt,
                    onLockAlt: _lockTouchAlt,
                    shift: _touchShift,
                    onToggleShift: _toggleTouchShift,
                    onLockShift: _lockTouchShift,
                    onSendSequence: _sendTouchSequence,
                    onPaste: () => unawaited(_paste()),
                    onOpenComposer: _showComposer,
                    onOpenSearch: () => setState(() => _searching = !_searching),
                    onOpenSnippets: widget.onOpenSnippets,
                    onOpenAiry: widget.onAskAgent == null ? null : () => widget.onAskAgent!(''),
                    onOpenInlineAi: _canOpenInlineAi ? _showInlineAi : null,
                    onGenerateDraft: _canGenerateMobileDraft() ? _generateMobileDraft : null,
                    prediction: ghost == null ? null : _aiCandidate,
                    onAcceptPrediction: ghost == null ? null : () => unawaited(_acceptGhost(ghost)),
                    suggestions: [
                      for (final c in visibleCandidates)
                        (label: c.displayText ?? c.text, detail: c.detail, isDir: c.directory != null),
                    ],
                    onAcceptSuggestion: visibleCandidates.isEmpty || candidateState.request == null
                        ? null
                        : (index) {
                            // The bar inserts the path itself; tapping a directory in the popup enters it instead.
                            final candidate = visibleCandidates[index];
                            unawaited(_session.acceptCommand(candidateState.request!, candidate.text));
                            _focus.requestFocus();
                          },
                    keyboardFocused: _focus.hasFocus,
                    onToggleKeyboard: () {
                      if (_focus.hasFocus) {
                        _focus.unfocus();
                      } else {
                        _focus.requestFocus();
                      }
                      setState(() {});
                    },
                  );
                },
              ),
          ],
        );
      },
    );
  }

  bool _canGenerateMobileDraft() {
    final service = _aiService;
    if (service == null) return false;
    return service.canGenerate(_session.readAiContext());
  }

  Future<String?> _generateMobileDraft(String instruction) async {
    final service = _aiService;
    if (service == null) return null;
    final context = _session.readAiContext();
    if (!service.canGenerate(context)) return null;
    final cancel = CancellationToken();
    try {
      final result = await service.generate(context, instruction, cancel, history: _session.readAiHistory(context));
      if (result.kind == TerminalAiGenerationKind.command && result.command != null) {
        return result.command;
      }
      return null;
    } on Object {
      return null;
    }
  }

  /// Scrolls so buffer row [y] sits in the middle of the view.
  void _reveal(int y) {
    final view = _view.currentState;
    if (view == null || !_scroll.hasClients) return;
    final line = view.renderTerminal.lineHeight;
    final position = _scroll.position;
    final target = y * line - position.viewportDimension / 2 + line / 2;
    _scroll.jumpTo(target.clamp(position.minScrollExtent, position.maxScrollExtent));
  }

  String _message(AppLocalizations l, TerminalSession s) =>
      s.error == null ? l.disconnected : connectErrorText(l, s.error);
}

class _ZModemCard extends StatelessWidget {
  const _ZModemCard({required this.transfer, this.onCancel});

  final ZModemTransfer transfer;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final failed = transfer.status == ZModemStatus.failed;
    final label = switch (transfer.status) {
      ZModemStatus.running => transfer.upload ? l.zmodemSending(transfer.name) : l.zmodemReceiving(transfer.name),
      ZModemStatus.completed =>
        transfer.upload ? l.zmodemSent(transfer.name) : l.zmodemSaved(transfer.path ?? transfer.name),
      ZModemStatus.cancelled => l.zmodemCancelled,
      ZModemStatus.failed => l.zmodemFailed,
    };
    return Card(
      key: const ValueKey('terminal-zmodem-card'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.sm, Space.sm),
          child: Row(
            children: [
              Icon(
                transfer.upload ? AppIcons.upload_outlined : AppIcons.download_outlined,
                size: 18,
                color: failed ? scheme.error : scheme.primary,
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
                    if (transfer.running) ...[
                      const SizedBox(height: Space.xs),
                      LinearProgressIndicator(value: transfer.fraction, minHeight: 2),
                      const SizedBox(height: Space.xs),
                      Text(
                        _bytes(transfer),
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ],
                ),
              ),
              if (onCancel != null)
                IconButton(
                  key: const ValueKey('terminal-zmodem-cancel'),
                  tooltip: l.cancel,
                  icon: Icon(AppIcons.close, size: 16),
                  visualDensity: VisualDensity.compact,
                  onPressed: onCancel,
                ),
            ],
          ),
        ),
      ),
    );
  }

  static String _bytes(ZModemTransfer transfer) {
    final done = formatFileSize(transfer.done);
    final total = transfer.total;
    return total == null ? done : '$done / ${formatFileSize(total)}';
  }
}

class _CopyNotice extends StatelessWidget {
  const _CopyNotice({required this.label, this.onAdd});

  final VoidCallback? onAdd;

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        key: const ValueKey('terminal-copy-notice'),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh.withValues(alpha: .94),
          borderRadius: BorderRadius.circular(Radii.pill),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
          boxShadow: overlayShadow(theme.brightness),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.check_rounded, size: 14, color: scheme.primary),
              const SizedBox(width: Space.xs),
              Text(label, style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface)),
              if (onAdd != null)
                Flexible(
                  child: TextButton(
                    onPressed: onAdd,
                    child: Text(AppLocalizations.of(context).addToSnippets, overflow: TextOverflow.ellipsis),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
