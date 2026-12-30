part of 'terminal_session.dart';

/// Control keys other than common line editing (Tab, Enter, Backspace, Ctrl+C/L/R/U/W), Esc, Alt keys and mouse reports.
final _windowKeys = RegExp(
  r'^(?:[\x00-\x02\x04-\x07\x0b\x0e-\x11\x13\x14\x16\x18-\x1a\x1c-\x1f]|\x1b(?:$|[^\[O]$|\[M|\[<))',
);

class _BrowseFrame {
  const _BrowseFrame(this.draft);
  final String draft;
}

extension _CommandAssistance on TerminalSession {
  void _semanticPrompt(TerminalSemanticPromptState state) {
    _semanticSeen = true;
    _semanticInput = state.content == TerminalSemanticPromptContent.input;
    if (_semanticInput) {
      _promptRow = _terminal.buffer.absoluteCursorY;
      _promptColumn = _terminal.buffer.cursorX;
      _submittedLine = null;
      _submittedText = null;
    } else {
      _promptRow = _promptColumn = null;
    }
  }

  String _rowText(int row, int start, int end) {
    final line = _terminal.buffer.lines[row];
    final text = StringBuffer();
    for (var x = start; x < end; x++) {
      // Width 0 is either the right half of a wide character or a cell the shell skipped over (ConPTY draws the
      // prompt after `cls` without its trailing space); only the first is no column of its own.
      if (line.getWidth(x) == 0 && x > 0 && line.getWidth(x - 1) == 2) continue;
      final code = line.getCodePoint(x);
      text.writeCharCode(code == 0 ? 32 : code);
      final combining = line.getCombiningCharacters(x);
      if (combining != null) text.write(combining);
    }
    return text.toString();
  }

  /// Strips unwritten trailing cells (such as wide-char wrap padding) while preserving real spaces (`code == 32`).
  int _rowContentEnd(int row, int minEnd) {
    final line = _terminal.buffer.lines[row];
    return max(minEnd, min(line.length, line.getTrimmedLength(line.length)));
  }

  int _logicalStartRow(int row) {
    final lines = _terminal.buffer.lines;
    var start = row;
    while (start > 0 && lines[start].isWrapped) {
      start--;
    }
    return start;
  }

  String _logicalLinePrefix(int row, int column) {
    final start = _logicalStartRow(row);
    final text = StringBuffer();
    for (var r = start; r <= row; r++) {
      final end = r == row ? column : _rowContentEnd(r, 0);
      text.write(_rowText(r, 0, end));
    }
    return text.toString();
  }

  /// Semantic marks come from the shell outside screen or tmux, which swallow those of the shell inside.
  bool get _semanticPrompts => _semanticSeen && !_terminal.isUsingAltBuffer;

  int? _promptStartRow() {
    final buffer = _terminal.buffer;
    final row = buffer.absoluteCursorY;
    if (row < 0 || row >= buffer.lines.length) return null;
    final start = _logicalStartRow(row);
    if (_semanticPrompts) {
      final promptRow = _promptRow;
      if (!_semanticInput || promptRow == null || promptRow > row) return null;
      if (promptRow >= start) return promptRow;
      return row - promptRow <= 32 ? promptRow : null;
    }
    final pasted = _pastedPromptLine;
    if (pasted != null) {
      final floor = max(0, row - 32);
      for (var r = start; r >= floor; r--) {
        if (identical(buffer.lines[r], pasted)) return r;
      }
      _pastedPromptLine = null;
    }
    return start;
  }

  String? _joinPromptRows(int fromRow, int fromColumn, int toRow, int toColumn, {required bool allowMultiline}) {
    final lines = _terminal.buffer.lines;
    final text = StringBuffer();
    for (var r = fromRow; r <= toRow; r++) {
      final colStart = r == fromRow ? fromColumn : 0;
      if (r > fromRow) {
        final line = lines[r];
        final prev = lines[r - 1];
        final prevMin = r - 1 == fromRow ? fromColumn : 0;
        final prevEnd = _rowContentEnd(r - 1, prevMin);
        final margin = line.length > 0 && line.getWidth(0) == 2 ? 1 : 0;
        final softWrapped = line.isWrapped || (prev.length > 0 && prevEnd >= prev.length - margin);
        if (!softWrapped) {
          if (!allowMultiline) return null;
          text.write('\n');
        }
      }
      final colEnd = r == toRow ? toColumn : _rowContentEnd(r, colStart);
      text.write(_rowText(r, colStart, colEnd));
    }
    return text.toString();
  }

  LocalShellKind? get _shellKind => localShell?.kind ?? linkTarget?.localShellKind;

  CompletionSyntax get _completionSyntax => switch (_shellKind) {
    LocalShellKind.powershell || LocalShellKind.pwsh => CompletionSyntax.powershell,
    LocalShellKind.cmd => CompletionSyntax.cmd,
    _ => CompletionSyntax.posix,
  };

  PathStyle get _completionPathStyle => _shellKind?.isWindowsShell == true ? PathStyle.windows : PathStyle.posix;

  String? _visiblePromptCommand(String before, String tail, {bool allowMultiline = false}) {
    final kind = _shellKind;
    if (kind != null) {
      if (kind == LocalShellKind.unix && localShell?.usesPosixSyntax == false) return null;
      if (kind == LocalShellKind.bash ||
          kind == LocalShellKind.zsh ||
          kind == LocalShellKind.sh ||
          kind == LocalShellKind.fish ||
          kind == LocalShellKind.unix) {
        return visibleUnixShellCommand(
          before,
          tail,
          percent: kind == LocalShellKind.zsh,
          fish: kind == LocalShellKind.fish,
          allowMultiline: allowMultiline,
        );
      }
      return visibleLocalShellCommand(
        before,
        tail,
        powershell: kind == LocalShellKind.powershell || kind == LocalShellKind.pwsh,
        bash: kind == LocalShellKind.gitBash,
        allowMultiline: allowMultiline,
      );
    }
    // SSH also often prints a bare `$ ` or `# `; the same Bash prompt rule applies there.
    return visibleUnixShellCommand(before, tail, allowMultiline: allowMultiline);
  }

  /// Reads the echoed prompt command across soft-wrapped rows, and when [allowMultiline] is set also across hard
  /// newlines inside a verified semantic or bracketed-paste prompt.
  String? _echoedCommand({bool allowMultiline = false}) {
    if (!canInsert || _inputPending) return null;
    final line = _promptLine(allowMultiline: allowMultiline);
    return line == null || _terminal.isUsingAltBuffer && line.prompt != _innerPrompt ? null : line.command;
  }

  /// The prompt text and command on the cursor's line. In the alternate screen it only looks like a prompt, until the
  /// server confirms a shell inside screen or tmux (docs/TERMINAL_ASSISTANCE.md).
  ({String prompt, String command})? _promptLine({bool allowMultiline = false}) {
    final buffer = _terminal.buffer;
    final row = buffer.absoluteCursorY, column = buffer.cursorX;
    if (row < 0 || row >= buffer.lines.length) return null;
    final line = buffer.lines[row];
    if (column > 0 && column < line.length && line.getWidth(column) == 0 && line.getWidth(column - 1) == 2) return null;
    if (identical(line, _submittedLine)) return null;
    if (row + 1 < buffer.lines.length && buffer.lines[row + 1].isWrapped) return null;
    final start = _promptStartRow();
    if (start == null || identical(buffer.lines[start], _submittedLine)) return null;
    final tail = _rowText(row, column, line.length);
    if (tail.trim().isNotEmpty) return null;
    if (_semanticPrompts) {
      final promptColumn = _promptColumn ?? 0;
      if (start == row && column < promptColumn) return null;
      final command = _joinPromptRows(start, promptColumn, row, column, allowMultiline: allowMultiline);
      if (command == null) return null;
      final valid = allowMultiline ? validTerminalAiDraft(command) : commandIsSingleLine(command);
      return valid ? (prompt: '', command: command) : null;
    }
    final before = _joinPromptRows(start, 0, row, column, allowMultiline: allowMultiline);
    if (before == null) return null;
    final command = _visiblePromptCommand(before, tail, allowMultiline: allowMultiline);
    return command == null ? null : (prompt: before.substring(0, before.length - command.length), command: command);
  }

  String? get _visibleInnerPrompt => _terminal.isUsingAltBuffer ? _promptLine()?.prompt : null;

  /// Asks the server once about each prompt that shows up in the alternate screen.
  void _checkInnerPrompt() {
    if (_lease == null || _innerCheck != null) return;
    final prompt = _visibleInnerPrompt;
    if (prompt == null || prompt == _innerPrompt || prompt == _innerRefused) return;
    _innerCheck = Timer(const Duration(milliseconds: 150), () {
      _innerCheck = null;
      unawaited(_look(force: true));
    });
  }

  /// What a lookup says about the prompt that was visible when it started.
  void _settleInnerPrompt(String? asked, {required bool shell}) {
    if (!_terminal.isUsingAltBuffer) return;
    if (asked != null && asked == _visibleInnerPrompt) {
      _innerPrompt = shell ? asked : null;
      _innerRefused = shell ? null : asked;
      _finishRecognizedCommandResult();
      _syncCommandDraft();
    } else {
      _checkInnerPrompt();
    }
  }

  void _forgetInnerPrompt() {
    _innerPrompt = _innerRefused = null;
    _innerCheck?.cancel();
    _innerCheck = null;
  }

  /// A key that may show another screen or tmux window makes what is known about the current one stale. Those programs
  /// take the key after their prefix too.
  void _noteWindowKey(String data) {
    if (!_terminal.isUsingAltBuffer) {
      _windowKey = false;
      return;
    }
    final key = _windowKeys.hasMatch(data);
    if (!key && !_windowKey) return;
    _windowKey = key || data.startsWith('\x1b');
    _discardPendingCommandResult();
    _forgetDirectory();
    if (_directory.followed) _lookSoon(const [Duration(milliseconds: 400)]);
  }

  void _syncPromptDirectory() {
    if (!isLocal || _reported != null || _terminal.isUsingAltBuffer) return;
    final buffer = _terminal.buffer;
    final row = buffer.absoluteCursorY, column = buffer.cursorX;
    if (row < 0 || row >= buffer.lines.length) return;
    final start = _promptStartRow();
    if (start == null) return;
    final before = _joinPromptRows(start, 0, row, column, allowMultiline: false);
    if (before == null) return;
    String? previousLine;
    if (_shellKind == LocalShellKind.gitBash && start > 0) {
      final prevStart = _logicalStartRow(start - 1);
      previousLine = _joinPromptRows(prevStart, 0, start - 1, _rowContentEnd(start - 1, 0), allowMultiline: false);
    }
    final dir = visiblePromptDirectory(before, localKind: _shellKind, previousLine: previousLine);
    if (dir != null && dir != _directory.value) _directory.value = dir;
  }

  bool _requestCurrent(CommandCompletionRequest request) =>
      !_closed &&
      canInsert &&
      request.generation == _shellGeneration &&
      request.revision == _draftRevision &&
      identical(_assistance.value.request, request);

  void _cancelCompletion() {
    _completionTimer?.cancel();
    _completionCancel?.cancel();
    _completionCancel = null;
    _browseStack.clear();
  }

  void _syncCommandDraft() {
    if (_closed) return;
    final text = _echoedCommand();
    if (text != null) _syncPromptDirectory();
    final previous = _assistance.value.request;
    if (previous?.text == text && previous?.generation == _shellGeneration) return;
    _cancelCompletion();
    final revision = ++_draftRevision;
    if (text == null) {
      _assistance.value = const CommandAssistanceState();
      return;
    }
    final request = CommandCompletionRequest(
      text: text,
      generation: _shellGeneration,
      revision: revision,
      directory: _directory.value,
    );
    _assistance.value = CommandAssistanceState(request: request);
    if (text.trim().isEmpty || _historyBrowsing) return;
    _completionTimer = Timer(const Duration(milliseconds: 180), () => _complete(request));
  }

  Future<void> _complete(CommandCompletionRequest request) async {
    _completionCancel?.cancel();
    final cancel = CancellationToken();
    _completionCancel = cancel;
    final draft = _browseStack.isEmpty ? request.text : _browseStack.last.draft;
    final depth = _browseStack.length;
    bool current() => !cancel.isCancelled && _requestCurrent(request);
    final local = <CommandCandidate>[if (depth == 0) ...localCommandCandidates(request.text, _commands)];
    var supplied = <CommandCandidate>[];
    CommandBrowseState? browse = depth == 0 ? null : CommandBrowseState(label: draft, depth: depth);
    var loading = true;
    void publish() {
      if (!current()) return;
      _assistance.value = CommandAssistanceState(
        request: request,
        candidates: mergeCommandCandidates(request.text, local, supplied),
        browse: browse,
        loading: loading,
      );
    }

    final syntax = _completionSyntax;
    publish();
    Future<void> optionalProvider() async {
      final provider = completionProvider;
      if (provider == null || depth != 0) return;
      final providerCancel = CancellationToken();
      unawaited(cancel.whenCancelled.then((_) => providerCancel.cancel()));
      try {
        supplied = await provider.complete(request, providerCancel).timeout(const Duration(seconds: 5));
        publish();
      } on Object {
        // Optional sources cannot change shell input or remove built-in results.
      } finally {
        providerCancel.cancel();
      }
    }

    final extra = optionalProvider();
    try {
      final context = CompletionContext.parse(draft, syntax: syntax);
      if (!context.supported) return;
      if (context.words.isEmpty &&
          context.current.start == 0 &&
          !isExplicitCompletionPath(context.current.value, syntax: syntax)) {
        final names = await _completionSpecs.commandNames();
        if (!current()) return;
        final prefix = context.current.value;
        final fold = syntax.isWindows;
        final lowerPrefix = fold ? prefix.toLowerCase() : prefix;
        final matched = <String>[];
        String? exact;
        for (final name in names) {
          final matches = fold ? name.toLowerCase().startsWith(lowerPrefix) : name.startsWith(prefix);
          if (!matches) continue;
          if (prefix.isNotEmpty && (fold ? name.toLowerCase() == lowerPrefix : name == prefix)) {
            exact ??= name;
          } else {
            matched.add(name);
          }
        }
        for (final name in [?exact, ...matched]) {
          final rest = name.substring(prefix.length);
          if (!canEncodeShellSuffix(rest, context.quote, atWordStart: prefix.isEmpty, syntax: syntax)) continue;
          final text =
              '$draft${encodeShellSuffix(rest, context.quote, atWordStart: prefix.isEmpty, close: true, syntax: syntax)} ';
          final metadata = completionCommandMetadata(name);
          final candidate = CommandCandidate(
            text,
            source: CommandCandidateSource.builtin,
            kind: CommandKind.command,
            displayText: name,
            detail: metadata?.description,
            preview: metadata?.canBrowse == true ? text : null,
          );
          if (metadata?.description case final original?) _translationSources[candidate] = original;
          local.add(candidate);
        }
      } else {
        final completed = await _completionSpecs.complete(draft, syntax: syntax);
        if (!current()) return;
        final result = completed.result;
        for (final item in result.suggestions) {
          if (item.isAppendOnly) local.add(_specCandidate(draft, item));
        }
        final path = result.path;
        if (path != null) {
          browse = CommandBrowseState(
            label: path.directory.isEmpty ? '.' : path.directory,
            depth: depth,
            load: CompletionLoad.loading,
          );
          publish();
          final source = remotePaths ?? _ownedPaths;
          final pathStyle = source is RemotePathBrowser ? source.style : _completionPathStyle;
          var typedDirectory = path.directory;
          final rawPath = draft.substring(path.valueStart);
          // Quoted/escaped tildes, and option values after '=', name a literal directory.
          if (typedDirectory.startsWith('~') && (path.tokenPrefix.isNotEmpty || !rawPath.startsWith('~'))) {
            typedDirectory = pathStyle == PathStyle.windows ? '.\\$typedDirectory' : './$typedDirectory';
          }
          String? cwd = request.directory ?? _directory.value;
          var directory = RemotePaths.absolute(typedDirectory, style: pathStyle);
          if (directory == null && source != null) {
            if (source is LinkedRemotePathSource) {
              // The desktop may have run a command since the previous draft.
              try {
                cwd = await source.workingDirectory(cancel) ?? _reported;
              } on RemotePathException {
                cwd = _reported;
              }
            } else if (RemotePaths.absolute(typedDirectory, cwd: cwd, style: pathStyle) == null) {
              cwd = await _look(force: true);
            }
            directory = RemotePaths.absolute(typedDirectory, cwd: cwd, style: pathStyle);
          }
          if (!current()) return;
          if (source == null || directory == null) {
            browse = CommandBrowseState(
              label: path.directory.isEmpty ? '.' : path.directory,
              depth: depth,
              load: CompletionLoad.unavailable,
            );
          } else {
            try {
              final listing = await source.browse(
                RemotePathQuery(directory: directory, prefix: path.namePrefix, foldersOnly: path.foldersOnly),
                cancel: cancel,
              );
              if (!current()) return;
              final suggestions = path.resolve([
                for (final entry in listing.entries) CompletionPathEntry(entry.name, isDirectory: entry.enterable),
              ]);
              for (final item in suggestions) {
                if (item.isAppendOnly) local.add(_specCandidate(draft, item, path: true));
              }
              browse = CommandBrowseState(
                label: path.directory.isEmpty ? (cwd ?? '.') : path.directory,
                depth: depth,
                truncated: listing.truncated || result.truncated,
              );
            } on RemotePathException catch (e) {
              if (!current()) return;
              browse = CommandBrowseState(
                label: path.directory.isEmpty ? '.' : path.directory,
                depth: depth,
                load: e.kind == RemotePathFailure.unavailable ? CompletionLoad.unavailable : CompletionLoad.failed,
              );
            }
          }
        }
      }
      if (depth == 0) {
        for (final snippet in _snippets()) {
          if (snippet.text.startsWith(request.text) && commandIsSingleLine(snippet.text)) {
            local.add(CommandCandidate(snippet.text, source: CommandCandidateSource.snippet, detail: snippet.label));
          }
        }
      }
    } on Object {
      // Optional specs and path sources leave history and snippets available.
    } finally {
      loading = false;
      publish();
      await extra;
      if (identical(_completionCancel, cancel)) _completionCancel = null;
    }
  }

  CommandCandidate _specCandidate(String draft, SpecSuggestion item, {bool path = false}) {
    final replacement = item.applyTo(draft);
    final text = item.appendSpace ? '$replacement ' : replacement;
    final directory = item.kind == SpecSuggestionKind.folder;
    final branch = !directory && item.canBrowse;
    final candidate = CommandCandidate(
      text,
      source: path ? CommandCandidateSource.path : CommandCandidateSource.builtin,
      kind: switch (item.kind) {
        SpecSuggestionKind.command => CommandKind.command,
        SpecSuggestionKind.subcommand => CommandKind.subcommand,
        SpecSuggestionKind.option => CommandKind.option,
        _ => CommandKind.argument,
      },
      displayText: item.display,
      detail: item.description,
      directory: directory ? item.value : null,
      preview: directory || branch ? (branch && !text.endsWith(' ') ? '$text ' : text) : null,
    );
    if (!path && item.description != null) _translationSources[candidate] = item.description!;
    return candidate;
  }

  bool _browseCommand(CommandCompletionRequest request, CommandCandidate candidate) {
    final draft = candidate.preview;
    if (!_requestCurrent(request) ||
        draft == null ||
        !draft.startsWith(request.text) ||
        !commandIsSingleLine(draft) ||
        _browseStack.length >= 32 ||
        (_browseStack.isNotEmpty && draft == _browseStack.last.draft)) {
      return false;
    }
    _browseStack.add(_BrowseFrame(draft));
    unawaited(_complete(request));
    return true;
  }

  bool _returnCommandBrowse() {
    final request = _assistance.value.request;
    if (request == null || !_requestCurrent(request) || _browseStack.isEmpty) return false;
    _browseStack.removeLast();
    unawaited(_complete(request));
    return true;
  }

  void _rememberCommand(String text) {
    _commands.remember(text);
    _savedHistory?.remember(text);
    _history.value = _commands.commands;
    if (validTerminalAiCommand(text) && !text.startsWith(' ') && !terminalAiSensitiveText(text)) {
      final entry = TerminalAiHistoryEntry(text: text, at: DateTime.now(), generation: _shellGeneration);
      _aiHistory.add(entry);
      final bounded = _storedAiHistory(_aiHistory);
      _aiHistory
        ..clear()
        ..addAll(bounded);
      _historyRevision++;
      if (_aiHistory.any((candidate) => identical(candidate, entry))) _beginCommandResult(entry);
    }
  }

  void _invalidateCommandDraft() {
    _cancelCompletion();
    _draftRevision++;
    _assistance.value = const CommandAssistanceState();
  }

  void _markCommandSubmitted() {
    final buffer = _terminal.buffer;
    final row = buffer.absoluteCursorY;
    _submittedLine = row >= 0 && row < buffer.lines.length ? buffer.lines[row] : null;
    _submittedText = _submittedLine == null ? null : _rowText(row, 0, buffer.cursorX);
  }

  void _submitCommand() {
    _historyBrowsing = false;
    _pastedPromptLine = null;
    final text = _echoedCommand();
    // Enter inside a running integrated command is input to it; its D boundary still closes the result.
    if (text != null || _pendingCommandResult?.start == null) _discardPendingCommandResult();
    if (text != null) _rememberCommand(text);
    _markCommandSubmitted();
    _semanticInput = false;
    _invalidateCommandDraft();
    _aiTask?.submit(_pendingCommandResult);
  }

  void _resetCommandDraft() {
    _stopAiTask();
    _shellGeneration++;
    _clearAiHistory();
    _semanticSeen = _semanticInput = false;
    _promptRow = _promptColumn = null;
    _submittedLine = null;
    _submittedText = null;
    _pastedPromptLine = null;
    _inputPending = _historyBrowsing = false;
    _ownedPaths?.dispose();
    _ownedPaths = null;
    _reported = null;
    _directoryRevision++;
    _directoryLookup = null;
    _directory.value = null;
    _forgetInnerPrompt();
    _windowKey = false;
    _invalidateCommandDraft();
  }

  Future<InsertResult> _acceptCommand(CommandCompletionRequest request, String text) async {
    if (!canInsert) return InsertResult.unavailable;
    if (!commandIsSingleLine(text) || !text.startsWith(request.text)) return InsertResult.rejected;
    if (request.generation != _shellGeneration ||
        request.revision != _draftRevision ||
        _echoedCommand() != request.text) {
      return InsertResult.stale;
    }
    final suffix = text.substring(request.text.length);
    if (suffix.isEmpty) return InsertResult.sent;
    _terminal.paste(suffix);
    _invalidateCommandDraft();
    _acceptedSuffix = (
      sequence: _inputSequence,
      generation: _shellGeneration,
      command: text,
      runes: suffix.runes.length,
    );
    return InsertResult.sent;
  }

  bool _undoAcceptedCommand() {
    final accepted = _acceptedSuffix;
    _acceptedSuffix = null;
    if (accepted == null ||
        !canInsert ||
        accepted.sequence != _inputSequence ||
        accepted.generation != _shellGeneration ||
        _echoedCommand() != accepted.command) {
      return false;
    }
    for (var i = 0; i < accepted.runes; i++) {
      if (!_terminal.keyInput(TerminalKey.backspace)) return i > 0;
    }
    return true;
  }
}
