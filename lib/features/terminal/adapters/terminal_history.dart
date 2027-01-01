part of 'terminal_session.dart';

/// Apply Mac editing keys after app shortcuts, leaving full-screen apps and extended keyboard protocols in control.
class _MacCursorInput implements TerminalInputHandler {
  const _MacCursorInput();

  @override
  String? call(TerminalKeyboardEvent event) {
    final horizontal = event.key == TerminalKey.arrowLeft || event.key == TerminalKey.arrowRight;
    if (horizontal &&
        !event.shift &&
        !event.ctrl &&
        !event.altBuffer &&
        event.state.kittyKeyboardMode == 0 &&
        event.state.modifyOtherKeysMode == 0) {
      if (event.alt && !event.superKey) {
        // Use xterm2's Option+arrow word bindings without changing how other Option keys type text.
        event = event.copyWith(platform: TerminalTargetPlatform.macos);
      } else if (event.superKey && !event.alt) {
        // Readline and ZLE use Ctrl+A and Ctrl+E for the beginning and end of the line.
        final key = event.key == TerminalKey.arrowLeft ? TerminalKey.keyA : TerminalKey.keyE;
        event = event.copyWith(key: key, ctrl: true, superKey: false);
      }
    }
    return defaultInputHandler(event);
  }
}

/// Track destructive screen changes even when a TUI enters and leaves within one output chunk.
class _HistoryTerminal extends Terminal {
  _HistoryTerminal({required super.maxLines})
    : super(
        inputHandler: defaultTargetPlatform == TargetPlatform.macOS ? const _MacCursorInput() : defaultInputHandler,
      );
  var resultMutation = 0, cursorMutation = 0;

  /// Bumped when the visible screen is wiped, by either way of doing so.
  var clears = 0;
  void Function()? onResultStart;

  @override
  void lineFeed() {
    // Observe the parsed LF inside write(): redraw, output and prompt can arrive in one chunk.
    onResultStart?.call();
    super.lineFeed();
  }

  /// Offered each single character the view types before it reaches the shell; true means it was handled.
  bool Function(String text)? onTyped;

  @override
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool superKey = false,
    bool capsLock = false,
    bool numLock = false,
    TerminalKeyEventType type = TerminalKeyEventType.press,
    String? text,
  }) {
    if (text != null && type == TerminalKeyEventType.press && !ctrl && !alt && !superKey) {
      if (onTyped?.call(text) ?? false) return true;
    }
    return super.keyInput(
      key,
      shift: shift,
      alt: alt,
      ctrl: ctrl,
      superKey: superKey,
      capsLock: capsLock,
      numLock: numLock,
      type: type,
      text: text,
    );
  }

  @override
  void useAltBuffer() {
    resultMutation++;
    super.useAltBuffer();
  }

  @override
  void reset() {
    resultMutation++;
    super.reset();
  }

  @override
  void softReset() {
    resultMutation++;
    super.softReset();
  }

  @override
  void resize(int width, int height, [int? pixelWidth, int? pixelHeight]) {
    if (width != viewWidth || height != viewHeight) resultMutation++;
    super.resize(width, height, pixelWidth, pixelHeight);
  }

  @override
  void setCursor(int x, int y) {
    if (!_skipsBlank(x, y)) cursorMutation++;
    super.setCursor(x, y);
  }

  /// ConPTY writes blank lines and indentation as a jump ahead over empty cells.
  bool _skipsBlank(int x, int y) {
    final from = buffer.cursorY, top = buffer.absoluteCursorY - from;
    if (originMode || y < from || y == from && x < buffer.cursorX || top + y >= buffer.lines.length) return false;
    for (var row = from; row <= y; row++) {
      final line = buffer.lines[top + row], end = row == y ? min(x, line.length) : line.length;
      for (var column = row == from ? buffer.cursorX : 0; column < end; column++) {
        if (!const {0, 32}.contains(line.getCodePoint(column))) return false;
      }
    }
    return true;
  }

  @override
  void setCursorY(int y) {
    cursorMutation++;
    super.setCursorY(y);
  }

  @override
  void moveCursorY(int amount) {
    cursorMutation++;
    super.moveCursorY(amount);
  }

  @override
  void cursorNextLine(int amount) {
    cursorMutation++;
    super.cursorNextLine(amount);
  }

  @override
  void cursorPrecedingLine(int amount) {
    cursorMutation++;
    super.cursorPrecedingLine(amount);
  }

  @override
  void scrollUp(int amount) {
    resultMutation++;
    super.scrollUp(amount);
  }

  @override
  void scrollDown(int amount) {
    resultMutation++;
    super.scrollDown(amount);
  }

  @override
  void setMargins(int top, [int? bottom]) {
    resultMutation++;
    super.setMargins(top, bottom);
  }

  @override
  void setLeftRightMargins(int left, [int? right]) {
    resultMutation++;
    super.setLeftRightMargins(left, right);
  }

  @override
  void eraseScrollbackOnly() {
    resultMutation++;
    super.eraseScrollbackOnly();
  }

  @override
  void restoreCursor() {
    cursorMutation++;
    super.restoreCursor();
  }

  @override
  void reverseIndex() {
    resultMutation++;
    super.reverseIndex();
  }

  @override
  void eraseDisplayBelow() {
    resultMutation++;
    if (buffer.cursorX == 0 && buffer.cursorY == 0) clears++;
    super.eraseDisplayBelow();
  }

  @override
  void eraseDisplayAbove() {
    resultMutation++;
    super.eraseDisplayAbove();
  }

  @override
  void eraseDisplay() {
    resultMutation++;
    clears++;
    super.eraseDisplay();
  }

  @override
  void insertLines(int amount) {
    resultMutation++;
    super.insertLines(amount);
  }

  @override
  void deleteLines(int amount) {
    resultMutation++;
    super.deleteLines(amount);
  }
}

class _PendingCommandResult {
  _PendingCommandResult(this.entry, this.submitted, this.prefix, this.mutation, this.screenGeneration, {this.inner});
  final TerminalAiHistoryEntry entry;
  final CellAnchor submitted;
  final String prefix;
  final int mutation, screenGeneration;
  int? cursorMutation;
  CellAnchor? start;
  TerminalAiHistoryBoundary? boundary;

  /// Set inside screen or tmux, which redraw at will: the result is then found by its text, not by [submitted].
  final _InnerSubmission? inner;

  /// Completes with the finished record, or null when the boundary was lost or the record was dropped.
  final done = Completer<TerminalAiHistoryEntry?>();

  void dispose([TerminalAiHistoryEntry? result]) {
    submitted.dispose();
    start?.dispose();
    if (!done.isCompleted) done.complete(result);
  }
}

/// The submitted line as it stood on screen: [rows] below its first one, ending at [column].
class _InnerSubmission {
  _InnerSubmission(this.text, this.rows, this.column, this.size, this.clears);
  final String text;
  final int rows, column, clears;
  final (int, int) size;
}

extension _TerminalHistoryResults on TerminalSession {
  void _discardPendingCommandResult() {
    final pending = _pendingCommandResult;
    if (pending == null) return;
    _terminal.onResultStart = null;
    pending.dispose();
    _pendingCommandResult = null;
  }

  void _clearAiHistory() {
    _discardPendingCommandResult();
    _aiHistory.clear();
    _aiExchanges.clear();
    _historyRevision++;
  }

  void _beginCommandResult(TerminalAiHistoryEntry entry) {
    _discardPendingCommandResult();
    if (pendingOutputBytes != 0 || _echoedCommand() != entry.text) return;
    final buffer = _terminal.mainBuffer;
    if (_terminal.isUsingAltBuffer) {
      final screen = _terminal.buffer, row = screen.absoluteCursorY, start = _promptStartRow()!;
      final text = _joinPromptRows(start, 0, row, screen.cursorX, allowMultiline: false);
      if (text == null) return;
      _pendingCommandResult = _PendingCommandResult(
        entry,
        buffer.createAnchorFromCursor(),
        text,
        _terminal.resultMutation,
        buffer.screenClearGeneration,
        inner: _InnerSubmission(text, row - start, screen.cursorX, (cols, rows), _terminal.clears),
      );
      return;
    }
    final pending = _pendingCommandResult = _PendingCommandResult(
      entry,
      buffer.createAnchorFromCursor(),
      _logicalLinePrefix(buffer.absoluteCursorY, buffer.cursorX),
      _terminal.resultMutation,
      buffer.screenClearGeneration,
    );
    // Readline may move up to redraw a wrapped paste before accepting it. Only cursor
    // movement is tolerated here; destructive changes remain tracked from submission.
    _terminal.onResultStart = () {
      _terminal.onResultStart = null;
      if (!buffer.ownsAnchor(pending.submitted) || buffer.absoluteCursorY != pending.submitted.y) {
        _discardPendingCommandResult();
        return;
      }
      pending.cursorMutation = _terminal.cursorMutation;
    };
  }

  bool _resultBoundaryCurrent(_PendingCommandResult pending) {
    final buffer = _terminal.mainBuffer;
    return pending.entry.generation == _shellGeneration &&
        !_terminal.isUsingAltBuffer &&
        pending.mutation == _terminal.resultMutation &&
        (pending.cursorMutation == null || pending.cursorMutation == _terminal.cursorMutation) &&
        pending.screenGeneration == buffer.screenClearGeneration &&
        buffer.ownsAnchor(pending.submitted) &&
        _logicalLinePrefix(pending.submitted.y, pending.submitted.x) == pending.prefix;
  }

  void _recordExitCodeOnly(_PendingCommandResult pending, int exitCode, TerminalAiHistoryBoundary boundary) {
    final index = _aiHistory.indexWhere((entry) => identical(entry, pending.entry));
    if (index < 0) {
      _discardPendingCommandResult();
      return;
    }
    final result = _aiHistory[index] = pending.entry.withResult(
      status: TerminalAiHistoryResultStatus.unavailable,
      output: '',
      exitCode: exitCode,
      boundary: boundary,
    );
    pending.done.complete(result);
    final bounded = _storedAiHistory(_aiHistory);
    _aiHistory
      ..clear()
      ..addAll(bounded);
    _historyRevision++;
    _discardPendingCommandResult();
  }

  void _historyOsc(String code, List<String> arguments) {
    if (code != '133' && code != '633' || arguments.isEmpty) return;
    // Some shells mark execution before sending a line feed.
    if (arguments.first == 'C') _terminal.onResultStart?.call();
    final pending = _pendingCommandResult;
    if (pending == null || pending.inner != null) return;
    final boundary = code == '133' ? TerminalAiHistoryBoundary.osc133 : TerminalAiHistoryBoundary.osc633;
    final current = _resultBoundaryCurrent(pending);
    if (!current && arguments.first != 'D') {
      _discardPendingCommandResult();
      return;
    }
    switch (arguments.first) {
      case 'C':
        if (pending.start != null) {
          _discardPendingCommandResult();
          return;
        }
        pending.start = _terminal.mainBuffer.createAnchorFromCursor();
        pending.boundary = boundary;
        break;
      case 'D':
        final exitCode = arguments.length > 1 && RegExp(r'^-?\d{1,10}$').hasMatch(arguments[1])
            ? int.tryParse(arguments[1])
            : null;
        if (!current || pending.start == null || pending.boundary != boundary) {
          // Screen cursor/scroll mutations or syntax errors without 133;C still have a reliable exit code.
          if (pending.entry.generation == _shellGeneration && exitCode != null) {
            _recordExitCodeOnly(pending, exitCode, boundary);
          } else {
            _discardPendingCommandResult();
          }
          return;
        }
        _finishCommandResult(_terminal.mainBuffer.absoluteCursorY, _terminal.mainBuffer.cursorX, exitCode: exitCode);
        break;
      case 'A' || 'B' || 'N':
        // A new semantic prompt without a matched execution end cannot prove an output range.
        _discardPendingCommandResult();
    }
  }

  void _finishRecognizedCommandResult() {
    final pending = _pendingCommandResult;
    if (pending == null || pending.start != null) return;
    if (pending.inner case final inner?) return _finishInnerResult(pending, inner);
    // A split redraw may temporarily erase the submitted prefix.
    if (pending.cursorMutation == null && pending.mutation == _terminal.resultMutation) return;
    if (!_resultBoundaryCurrent(pending)) {
      _discardPendingCommandResult();
      return;
    }
    if (_semanticPrompts || _echoedCommand() != '') return;
    final buffer = _terminal.mainBuffer;
    if (buffer.absoluteCursorY <= pending.submitted.y) return;
    if (pending.prefix.length < pending.entry.text.length ||
        _rowText(buffer.absoluteCursorY, 0, buffer.cursorX) !=
            pending.prefix.substring(0, pending.prefix.length - pending.entry.text.length)) {
      _discardPendingCommandResult();
      return;
    }
    pending.start = buffer.createAnchor(pending.submitted.x, pending.submitted.y);
    pending.boundary = TerminalAiHistoryBoundary.prompt;
    _finishCommandResult(buffer.absoluteCursorY, 0);
  }

  /// Takes what stands between the submitted line and the new prompt, or all above it once that line scrolled away.
  void _finishInnerResult(_PendingCommandResult pending, _InnerSubmission inner) {
    if (!_terminal.isUsingAltBuffer || inner.size != (cols, rows)) return _discardPendingCommandResult();
    if (_echoedCommand() != '') return;
    final buffer = _terminal.buffer, end = _promptStartRow()!;
    var row = end - inner.rows - 1;
    while (row >= 0 &&
        _joinPromptRows(row, 0, row + inner.rows, inner.column, allowMultiline: false)?.trimRight() !=
            inner.text.trimRight()) {
      row--;
    }
    // Without that line a wiped screen may hold what a full-screen program left behind.
    if (row < 0 && inner.clears != _terminal.clears) return _discardPendingCommandResult();
    pending.boundary = TerminalAiHistoryBoundary.prompt;
    _storeCommandResult(pending, buffer, row < 0 ? 0 : row + inner.rows + 1, end, 0, truncated: row < 0);
  }

  void _finishCommandResult(int endRow, int endColumn, {int? exitCode}) {
    final pending = _pendingCommandResult;
    if (pending == null) return;
    final start = pending.start, buffer = _terminal.mainBuffer;
    if (!_resultBoundaryCurrent(pending) ||
        start == null ||
        !buffer.ownsAnchor(start) ||
        endRow < start.y ||
        endRow == start.y && endColumn < start.x) {
      _discardPendingCommandResult();
      return;
    }
    final firstRow = start.y + (pending.boundary == TerminalAiHistoryBoundary.prompt ? 1 : 0);
    _storeCommandResult(pending, buffer, firstRow, endRow, endColumn, exitCode: exitCode);
  }

  void _storeCommandResult(
    _PendingCommandResult pending,
    Buffer buffer,
    int firstRow,
    int endRow,
    int endColumn, {
    int? exitCode,
    bool truncated = false,
  }) {
    final start = pending.start;
    final index = _aiHistory.indexWhere((entry) => identical(entry, pending.entry));
    if (index < 0) {
      _discardPendingCommandResult();
      return;
    }
    // Read past the 4096 kept, so a secret across that limit is masked before the cut.
    const readLimit = 8192;
    final text = StringBuffer(), wrapped = <int>{};
    var bytes = 0;
    rows:
    for (var row = firstRow; row <= endRow; row++) {
      if (row - firstRow == 200) {
        truncated = true;
        break;
      }
      final line = buffer.lines[row];
      final from = start != null && row == start.y ? start.x : 0;
      var to = row == endRow ? endColumn : line.length;
      while (to > from && (line.getCodePoint(to - 1) == 0 || line.getCodePoint(to - 1) == 32)) {
        to--;
      }
      if (row > firstRow) {
        if (bytes >= readLimit) {
          truncated = true;
          break;
        }
        text.write('\n');
        bytes++;
        // ConPTY and tmux leave wrapped rows unmarked; a full row may continue, but a key header never does.
        final previous = buffer.lines[row - 1];
        if (line.isWrapped ||
            previous.length > 0 &&
                previous.getTrimmedLength(previous.length) == previous.length &&
                !_rowText(row - 1, 0, previous.length).endsWith('-----')) {
          wrapped.add(row - firstRow);
        }
      }
      var tab = false;
      for (var column = from; column < to; column++) {
        final code = line.getCodePoint(column);
        // The right half of a wide character and the cells a tab spans are not text; a jumped-over cell is a space.
        if (line.getWidth(column) == 0 && (tab || column > 0 && line.getWidth(column - 1) == 2)) continue;
        tab = code == 9;
        final value = '${String.fromCharCode(code == 0 ? 32 : code)}${line.getCombiningCharacters(column) ?? ''}';
        final size = utf8.encode(value).length;
        if (bytes + size > readLimit) {
          truncated = true;
          break rows;
        }
        text.write(value);
        bytes += size;
      }
    }
    var output = terminalAiMaskedOutput(text.toString(), wrapped: wrapped);
    final encoded = utf8.encode(output);
    if (encoded.length > 4096) {
      var cut = 4096;
      while (encoded[cut] & 0xc0 == 0x80) {
        cut--;
      }
      output = utf8.decode(encoded.sublist(0, cut));
      truncated = true;
    }
    final result = _aiHistory[index] = pending.entry.withResult(
      status: truncated ? TerminalAiHistoryResultStatus.truncated : TerminalAiHistoryResultStatus.available,
      output: output,
      exitCode: exitCode,
      boundary: pending.boundary,
    );
    pending.done.complete(result);
    final bounded = _storedAiHistory(_aiHistory);
    _aiHistory
      ..clear()
      ..addAll(bounded);
    _historyRevision++;
    _discardPendingCommandResult();
  }
}
