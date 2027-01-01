part of 'terminal_session.dart';

extension _AssistancePane on _TerminalPaneState {
  bool _popupAvailable(CommandAssistanceState state) =>
      widget.active &&
      widget.visible &&
      !_searching &&
      !_composerOpen &&
      !_historyOpen &&
      !_inlineAiOpen &&
      _focus.hasFocus &&
      _completionCursor.value != null &&
      state.request != null &&
      !identical(_dismissedCandidateRequest, state.request) &&
      (state.candidates.isNotEmpty || state.browse != null);

  KeyEventResult? _assistanceKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return null;
    if (!_terminalCompositionReady) return null;
    final keys = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final modifier = mac ? keys.isMetaPressed : keys.isControlPressed;
    if (AppShortcuts.matches(ref.read(settingsProvider).shortcuts, AppShortcutAction.commandHistory, event)) {
      _showHistory();
      return KeyEventResult.handled;
    }
    final state = _session.commandAssistance.value;
    if (modifier &&
        !keys.isShiftPressed &&
        !keys.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.space &&
        state.request != null) {
      _session.reopenCommandCompletion();
      _update(() {
        _dismissedCandidateRequest = null;
        _candidateRequest = null;
        _syncCandidateSelection(state);
      });
      _scrollCandidateIntoView();
      _scheduleAi();
      return KeyEventResult.handled;
    }
    // Use Ctrl+Cmd+Right on macOS so Cmd+Right always moves to the end of the line.
    final wordModifier = keys.isControlPressed && (!mac || keys.isMetaPressed);
    if (wordModifier &&
        !keys.isShiftPressed &&
        !keys.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      if (_ghost case final ghost? when !_popupAvailable(state) || !_candidateMode) {
        unawaited(_acceptGhostWord(ghost));
        return KeyEventResult.handled;
      }
    }
    // Ctrl+Down/Up (Cmd on macOS) switch between cached AI candidates; with fewer than two the key stays the shell's.
    final shortcuts = ref.read(settingsProvider).shortcuts;
    for (final (action, step) in const [
      (AppShortcutAction.aiCandidateNext, 1),
      (AppShortcutAction.aiCandidatePrevious, -1),
    ]) {
      if (AppShortcuts.matches(shortcuts, action, event) && _cycleAiCandidate(step)) return KeyEventResult.handled;
    }
    // xterm's text input owns composing events; modified arrows keep shell/application shortcuts.
    if (keys.isControlPressed || keys.isMetaPressed || keys.isAltPressed || keys.isShiftPressed) return null;
    // Backspace right after an accepted completion removes the whole inserted suffix.
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.backspace && _session.undoAcceptedCommand()) {
      return KeyEventResult.handled;
    }
    final ghost = _ghost;
    _syncCandidateSelection(state);
    final enter = event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (enter) {
      _update(() {
        _dismissedCandidateRequest = state.request;
        _candidateMode = false;
      });
      _session.commandSubmitted();
      return null;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape &&
        (_popupAvailable(state) || _aiCompletionCancel != null || ghost != null && !_ghostFromHistory)) {
      _cancelAiCompletion();
      if (state.request?.text.isEmpty ?? false) _dismissedPrediction = _session.readAiContext().historyRevision;
      _update(() {
        _dismissedCandidateRequest = state.request;
        _candidateMode = false;
      });
      return KeyEventResult.handled;
    }
    if (!_popupAvailable(state)) {
      if (key == LogicalKeyboardKey.arrowRight && ghost != null) {
        unawaited(_acceptGhost(ghost));
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown) {
        _session.browseShellHistory();
      }
      return null;
    }
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      if (state.candidates.isEmpty) {
        _session.browseShellHistory();
        return null;
      }
      final next = _stepCandidate(key == LogicalKeyboardKey.arrowDown, state);
      if (next == null) {
        _showHistory(null, state.request!.text);
        return KeyEventResult.handled;
      }
      _update(() {
        _candidateIndex = next;
        _candidateText = state.candidates[_candidateIndex].identity;
        _candidateMode = true;
      });
      _scrollCandidateIntoView();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (_session.returnCommandBrowse()) return KeyEventResult.handled;
      _update(() => _dismissedCandidateRequest = state.request);
      return null;
    }
    if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.tab) {
      if (_candidateMode && state.request != null && state.candidates.isNotEmpty) {
        final candidate = state.candidates[_candidateIndex.clamp(0, state.candidates.length - 1)];
        if (key == LogicalKeyboardKey.tab) {
          unawaited(_session.acceptCommand(state.request!, candidate.text));
          return KeyEventResult.handled;
        }
        if (_session.browseCommand(state.request!, candidate)) return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        if (ghost != null) {
          unawaited(_acceptGhost(ghost));
          return KeyEventResult.handled;
        }
        _update(() => _dismissedCandidateRequest = state.request);
      }
      // Without an explicit selection Tab stays the shell's own completion.
      return null;
    }
    return null;
  }

  /// The leading history candidates, hidden until Up enters them.
  int _historyRows(CommandAssistanceState state) =>
      state.candidates.takeWhile((c) => c.source == CommandCandidateSource.history).length;

  /// The first candidate on screen: history shows only while one of its rows is selected or nothing else is left.
  int _firstShown(CommandAssistanceState state) {
    final history = _historyRows(state);
    return history == state.candidates.length || (_candidateMode && _candidateIndex < history) ? 0 : history;
  }

  /// Nothing is preselected. Down starts at the first non-history candidate and cycles through those; Up starts at
  /// the newest history entry and walks back. Past the oldest shown entry, null asks for the full history when more
  /// of it matches the draft.
  int? _stepCandidate(bool down, CommandAssistanceState state) {
    final length = state.candidates.length, history = _historyRows(state);
    if (!_candidateMode) {
      if (down) return history < length ? history : length - 1;
      return history > 0 ? history - 1 : length - 1;
    }
    if (down) {
      if (_candidateIndex + 1 < length) return _candidateIndex + 1;
      return history < length ? history : _candidateIndex;
    }
    if (_candidateIndex > 0) return _candidateIndex - 1;
    if (history == 0) return length - 1;
    return _historyMatches(state) > history ? null : 0;
  }

  int _historyMatches(CommandAssistanceState state) {
    final prefix = state.request?.text ?? '';
    return _session.commandHistory.value.where((c) => c.startsWith(prefix) && c != prefix).length;
  }

  void _syncCandidateSelection(CommandAssistanceState state) {
    final depth = state.browse?.depth ?? 0;
    final sameRequest = identical(_candidateRequest, state.request);
    if (!sameRequest || depth != _candidateBrowseDepth) {
      _completionPosition = null;
      // Browsing a level keeps an explicit selection going; a new draft starts with nothing selected.
      _candidatePreselect = sameRequest && state.request != null && (_candidateMode || _candidatePreselect);
      _candidateRequest = state.request;
      _candidateBrowseDepth = depth;
      _candidateText = null;
      _candidateIndex = 0;
      _candidateMode = false;
      _scrollCandidateIntoView();
    }
    if (state.candidates.isEmpty) return;
    if (_candidateText == null) {
      if (!_candidatePreselect) return;
      _candidatePreselect = false;
      _candidateText = state.candidates.first.identity;
      _candidateMode = true;
      _scrollCandidateIntoView();
      return;
    }
    final index = state.candidates.indexWhere((candidate) => candidate.identity == _candidateText);
    if (index < 0) {
      // A vanished async result must not silently retarget Tab to a different item.
      _candidateMode = false;
    } else {
      _candidateMode = true;
      if (_candidateIndex != index) {
        _candidateIndex = index;
        _scrollCandidateIntoView();
      }
    }
  }

  void _scrollCandidateIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_candidateScroll.hasClients) return;
      final row = max(CompletionSize.row, MediaQuery.textScalerOf(context).scale(13) + Space.lg);
      final position = _candidateScroll.position;
      final first = _firstShown(_session.commandAssistance.value);
      // With nothing selected the list rests at its top.
      final top = (_candidateMode ? max(0, _candidateIndex - first) : 0) * row, bottom = top + row;
      if (top < position.pixels) {
        _candidateScroll.jumpTo(top.clamp(0, position.maxScrollExtent));
      } else if (bottom > position.pixels + position.viewportDimension) {
        _candidateScroll.jumpTo((bottom - position.viewportDimension).clamp(0, position.maxScrollExtent));
      }
    });
  }

  void _cancelCandidateTranslations() {
    _candidateTranslationCancel?.cancel();
    _candidateTranslationCancel = null;
    _candidateTranslationOriginals = const {};
    _candidateTranslationLocale = null;
    _candidateTranslations = null;
  }

  void _scheduleCandidateTranslations() {
    if (_candidateTranslationsScheduled) return;
    _candidateTranslationsScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _candidateTranslationsScheduled = false;
      if (!mounted) return;
      final state = _session.commandAssistance.value;
      final locale = AppLocalizations.of(context).localeName.toLowerCase().replaceAll('_', '-').split('-').first;
      if (!_popupAvailable(state) ||
          locale != 'zh' ||
          !ref.read(settingsProvider).get(SettingKeys.completionTranslation) ||
          !_candidateScroll.hasClients) {
        _cancelCandidateTranslations();
        return;
      }
      final translations = _session._translations ?? ref.read<CompletionTranslations>(completionTranslationsProvider);
      final position = _candidateScroll.position;
      if (!position.hasContentDimensions || position.viewportDimension <= 0) {
        _cancelCandidateTranslations();
        return;
      }
      final rowHeight = max(CompletionSize.row, MediaQuery.textScalerOf(context).scale(13) + Space.lg);
      final shown = _firstShown(state);
      final first = (shown + (max(0, position.pixels) / rowHeight).floor()).clamp(0, state.candidates.length);
      final end = (shown + ((position.pixels + position.viewportDimension) / rowHeight).ceil()).clamp(
        first,
        state.candidates.length,
      );
      final originals = <String>{};
      for (var i = first; i < end; i++) {
        final candidate = state.candidates[i];
        final original = _session._translationSources[candidate];
        if (original != null) originals.add(original);
      }
      // Retain fulfilled rows in demand so cache notifications do not cancel their neighbors.
      if (identical(translations, _candidateTranslations) &&
          locale == _candidateTranslationLocale &&
          originals.length == _candidateTranslationOriginals.length &&
          originals.containsAll(_candidateTranslationOriginals)) {
        return;
      }
      _cancelCandidateTranslations();
      if (originals.isEmpty) return;
      _candidateTranslations = translations;
      _candidateTranslationOriginals = originals;
      _candidateTranslationLocale = locale;
      final cancel = _candidateTranslationCancel = CancellationToken();
      for (final original in originals) {
        if (translations.lookup(original, locale) == null) {
          unawaited(translations.translate(original, locale, cancel: cancel));
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Widget _completionOverlay() {
    final settings = ref.watch(settingsProvider);
    final translations = _session._translations ?? ref.watch<CompletionTranslations>(completionTranslationsProvider);
    return ScrollGutterScope(child: _completionList(translations, settings));
  }

  Offset? _draggedCompletionPosition(bool remember) =>
      remember ? _session._rememberedCompletionPosition : _completionPosition;

  void _setCompletionPosition(bool remember, Offset position) {
    if (remember) {
      _session._rememberedCompletionPosition = position;
    } else {
      _completionPosition = position;
    }
  }

  Widget _completionDragHandle(ColorScheme scheme, bool remember) => MouseRegion(
    cursor: SystemMouseCursors.move,
    child: GestureDetector(
      key: const ValueKey('command-completion-drag'),
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) {
        final pane = context.findRenderObject() as RenderBox;
        final popup = _completionSurface.currentContext!.findRenderObject() as RenderBox;
        _setCompletionPosition(remember, pane.globalToLocal(popup.localToGlobal(Offset.zero)));
      },
      onPanUpdate: (details) {
        final position = _draggedCompletionPosition(remember);
        if (position == null) return;
        final pane = context.findRenderObject() as RenderBox;
        final popup = _completionSurface.currentContext!.findRenderObject() as RenderBox;
        final target = position + details.delta;
        final maxX = max(Space.sm, pane.size.width - popup.size.width - Space.sm);
        final maxY = max(Space.sm, pane.size.height - popup.size.height - Space.sm);
        _update(() {
          _setCompletionPosition(remember, Offset(target.dx.clamp(Space.sm, maxX), target.dy.clamp(Space.sm, maxY)));
        });
      },
      child: SizedBox(
        width: double.infinity,
        height: Space.lg,
        child: Icon(AppIcons.drag_handle, size: Space.lg, color: scheme.onSurfaceVariant),
      ),
    ),
  );

  Widget _completionList(CompletionTranslations translations, Settings settings) => ListenableBuilder(
    listenable: Listenable.merge([_session.commandAssistance, _completionCursor, translations]),
    builder: (context, _) {
      final state = _session.commandAssistance.value;
      _syncCandidateSelection(state);
      _scheduleCandidateTranslations();
      if (!_popupAvailable(state)) {
        _completionPosition = null;
        return const SizedBox.shrink();
      }
      final scheme = Theme.of(context).colorScheme;
      final l = AppLocalizations.of(context);
      final draggable = settings.get(SettingKeys.completionPopupDraggable);
      final remember = settings.get(SettingKeys.completionPopupRememberPosition);
      final enabled = settings.get(SettingKeys.completionTranslation);
      final rowHeight = max(CompletionSize.row, MediaQuery.textScalerOf(context).scale(13) + Space.lg);
      final browse = state.browse;
      final locale = l.localeName.toLowerCase().replaceAll('_', '-').split('-').first;
      final gutter = ScrollGutterScope.gapOf(context);
      final rowEndPadding = gutter == 0 ? Space.sm : 0.0;
      String? originalDescription(CommandCandidate candidate) {
        final original = _session._translationSources[candidate] ?? candidate.detail;
        return original == null || original.trim().isEmpty ? null : original;
      }

      String? description(CommandCandidate candidate) {
        final original = originalDescription(candidate);
        if (original != null) {
          final trusted = _session._translationSources[candidate];
          return (trusted == null ? null : translations.lookup(trusted, locale)) ?? original;
        }
        if (locale != 'zh' || candidate.source != CommandCandidateSource.builtin) return null;
        return switch (candidate.kind) {
          CommandKind.command => l.completionCommand,
          CommandKind.subcommand => l.completionSubcommand,
          CommandKind.option => l.completionOption,
          _ => l.completionArgument,
        };
      }

      bool pending(CommandCandidate candidate) {
        final original = _session._translationSources[candidate];
        return enabled &&
            locale == 'zh' &&
            original != null &&
            identical(translations, _candidateTranslations) &&
            locale == _candidateTranslationLocale &&
            _candidateTranslationOriginals.contains(original) &&
            translations.lookup(original, locale) == null &&
            translations.isPending(original, locale);
      }

      double textWidth(String text, TextStyle? style) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      double widest(Iterable<String> texts, TextStyle? style) =>
          texts.fold(0.0, (width, text) => max(width, textWidth(text, style)));
      final titleWidth = min(
        CompletionSize.labelWidth,
        widest(state.candidates.map((c) => c.displayText ?? c.text), Theme.of(context).textTheme.bodyMedium),
      );
      final details = state.candidates.map(description).whereType<String>().toList();
      final detailWidth = min(
        CompletionSize.detailWidth,
        state.candidates.fold(0.0, (width, candidate) {
          final detail = description(candidate);
          return detail == null
              ? width
              : max(
                  width,
                  textWidth(detail, Theme.of(context).textTheme.bodySmall) + (pending(candidate) ? Space.xs + 12 : 0),
                );
        }),
      );
      final hasBranch = state.candidates.any((candidate) => candidate.preview != null);
      final width =
          (Space.sm +
                  rowEndPadding +
                  gutter +
                  14 +
                  Space.sm +
                  titleWidth +
                  (details.isEmpty ? 0 : Space.sm + detailWidth) +
                  (hasBranch ? Space.xs + 14 : 0))
              .clamp(CompletionSize.minWidth, CompletionSize.width)
              .toDouble();
      // One small centered line on top says what Up does next: enter the hidden history, or, with its rows shown and
      // more matching, open the full history. Tapping it does the same.
      final hiddenHistory = _firstShown(state);
      final historyRows = _historyRows(state);
      final historyMatches = historyRows > 0 ? _historyMatches(state) : 0;
      final hint = hiddenHistory > 0
          ? l.completionHistory
          : historyMatches > historyRows
          ? l.completionHistoryMore
          : null;
      final hintStyle = Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.2);
      final hintHeight = MediaQuery.textScalerOf(context).scale(hintStyle?.fontSize ?? 10) * 1.2 + Space.sm;
      // The location row only appears below the starting level, where it carries the way back.
      final location = browse != null && browse.depth > 0;
      final headerHeight =
          (draggable ? Space.lg : 0.0) + (location ? rowHeight : 0.0) + (hint != null ? hintHeight : 0.0);
      final status = browse == null
          ? null
          : switch (browse.load) {
              CompletionLoad.loading => l.completionLoading,
              CompletionLoad.failed => l.completionFailed,
              CompletionLoad.unavailable => l.completionUnavailable,
              CompletionLoad.ready => state.candidates.isEmpty ? l.completionEmpty : null,
            };
      final shown = hiddenHistory;
      final rows = state.candidates.isNotEmpty ? state.candidates.length - shown : (status == null ? 0 : 1);
      return Positioned.fill(
        child: CustomSingleChildLayout(
          delegate: CursorPopupLayout(
            cursor: _completionCursor.value!,
            preferredSize: Size(width, min(CompletionSize.maxHeight, headerHeight + rowHeight * rows + Space.sm)),
            position: draggable ? _draggedCompletionPosition(remember) : null,
          ),
          // A quick fade, as it opens while typing.
          child: Entrance(
            key: _completionSurface,
            duration: Motion.quick,
            offset: Offset.zero,
            child: PopupSurface(
              key: const ValueKey('command-completion-popup'),
              padding: const EdgeInsets.symmetric(vertical: Space.xs),
              opacity: settings.get(SettingKeys.completionPopupOpacity),
              child: SizedBox(
                width: width,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (draggable) _completionDragHandle(scheme, remember),
                    if (hint != null)
                      SizedBox(
                        key: const ValueKey('command-completion-history-hint'),
                        height: hintHeight,
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            canRequestFocus: false,
                            onTap: () {
                              if (hiddenHistory > 0) {
                                final candidate = state.candidates[hiddenHistory - 1];
                                _update(() {
                                  _candidateIndex = hiddenHistory - 1;
                                  _candidateText = candidate.identity;
                                  _candidateMode = true;
                                });
                                _focus.requestFocus();
                              } else {
                                _showHistory(null, state.request?.text ?? '');
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: Space.md),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Container(height: 1, color: scheme.outlineVariant.withValues(alpha: .5)),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: Space.xs),
                                    decoration: BoxDecoration(
                                      border: Border.all(color: scheme.outlineVariant),
                                      borderRadius: BorderRadius.circular(Space.xs),
                                    ),
                                    child: Text('↑', style: hintStyle?.copyWith(fontWeight: FontWeight.w600)),
                                  ),
                                  const SizedBox(width: Space.xs),
                                  // Not flexible: a flex share wider than the text would leave its rest after the
                                  // group and pull it off center.
                                  ConstrainedBox(
                                    constraints: BoxConstraints(maxWidth: width / 2),
                                    child: Text(
                                      '$hint $historyMatches',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: hintStyle,
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: Container(height: 1, color: scheme.outlineVariant.withValues(alpha: .5)),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (location)
                      SizedBox(
                        height: rowHeight,
                        child: Row(
                          children: [
                            IconButton(
                              tooltip: l.back,
                              icon: Icon(AppIcons.arrow_back, size: 14),
                              onPressed: _session.returnCommandBrowse,
                              visualDensity: VisualDensity.compact,
                            ),
                            Expanded(
                              child: Text(
                                browse.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ),
                            if (browse.load == CompletionLoad.loading)
                              const Padding(
                                padding: EdgeInsets.all(Space.sm),
                                child: SizedBox.square(
                                  dimension: 12,
                                  child: CircularProgressIndicator(strokeWidth: 1.5),
                                ),
                              ),
                          ],
                        ),
                      ),
                    if (state.candidates.isEmpty && status != null)
                      SizedBox(
                        height: rowHeight,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: Tooltip(
                              message: status,
                              child: Text(
                                status,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ),
                          ),
                        ),
                      )
                    else if (state.candidates.isNotEmpty)
                      Flexible(
                        child: ListView.builder(
                          controller: _candidateScroll,
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          itemCount: rows,
                          itemExtent: rowHeight,
                          itemBuilder: (context, row) {
                            final index = shown + row;
                            final candidate = state.candidates[index];
                            final title = candidate.displayText ?? candidate.text;
                            final detail = description(candidate);
                            final loading = pending(candidate);
                            final original = originalDescription(candidate);
                            final explanation = detail != null && original != null && detail != original
                                ? '$detail\n$original'
                                : detail;
                            final selected = _candidateMode && index == _candidateIndex;
                            return MouseRegion(
                              onHover: (event) {
                                if (event.delta == Offset.zero || event.position == _candidatePointer) return;
                                _candidatePointer = event.position;
                                _update(() {
                                  _candidateIndex = index;
                                  _candidateText = candidate.identity;
                                  _candidateMode = true;
                                });
                              },
                              child: Semantics(
                                selected: selected,
                                button: true,
                                label: detail == null ? title : '$title, $detail',
                                child: ListRowSurface(
                                  selected: selected,
                                  flatSelection: scheme.primaryContainer,
                                  child: InkWell(
                                    canRequestFocus: false,
                                    onTap: () {
                                      if (candidate.directory != null) {
                                        _session.browseCommand(state.request!, candidate);
                                      } else {
                                        unawaited(_session.acceptCommand(state.request!, candidate.text));
                                      }
                                      _focus.requestFocus();
                                    },
                                    onLongPress: () {
                                      unawaited(_session.acceptCommand(state.request!, candidate.text));
                                      _focus.requestFocus();
                                    },
                                    child: Padding(
                                      padding: EdgeInsetsDirectional.only(start: Space.sm, end: rowEndPadding),
                                      child: Row(
                                        children: [
                                          Icon(
                                            switch (candidate.source) {
                                              CommandCandidateSource.history => AppIcons.history,
                                              CommandCandidateSource.path =>
                                                candidate.directory != null
                                                    ? AppIcons.folder_outlined
                                                    : AppIcons.insert_drive_file_outlined,
                                              CommandCandidateSource.snippet => AppIcons.code,
                                              _ => switch (candidate.kind) {
                                                CommandKind.option => AppIcons.tune,
                                                CommandKind.subcommand => AppIcons.subdirectory_arrow_right,
                                                _ => AppIcons.terminal,
                                              },
                                            },
                                            size: 14,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                          const SizedBox(width: Space.sm),
                                          Expanded(
                                            child: LayoutBuilder(
                                              builder: (context, constraints) => Row(
                                                children: [
                                                  ConstrainedBox(
                                                    constraints: BoxConstraints(
                                                      maxWidth: min(
                                                        titleWidth,
                                                        constraints.maxWidth * (detail == null ? 1 : .5),
                                                      ),
                                                    ),
                                                    child: Tooltip(
                                                      message: title,
                                                      child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                                                    ),
                                                  ),
                                                  if (detail != null) ...[
                                                    const SizedBox(width: Space.sm),
                                                    Expanded(
                                                      child: Tooltip(
                                                        message: explanation!,
                                                        child: LayoutBuilder(
                                                          builder: (context, constraints) => Row(
                                                            children: [
                                                              Flexible(
                                                                child: Text(
                                                                  detail,
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: Theme.of(context).textTheme.bodySmall
                                                                      ?.copyWith(color: scheme.onSurfaceVariant),
                                                                ),
                                                              ),
                                                              if (loading && constraints.maxWidth >= Space.xs + 12) ...[
                                                                const SizedBox(width: Space.xs),
                                                                const SizedBox.square(
                                                                  dimension: 12,
                                                                  child: CircularProgressIndicator(strokeWidth: 1.5),
                                                                ),
                                                              ],
                                                            ],
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                            ),
                                          ),
                                          if (candidate.preview != null)
                                            Padding(
                                              padding: EdgeInsets.only(left: Space.xs),
                                              child: Icon(AppIcons.chevron_right, size: 14),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    if (browse?.truncated ?? false)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                        child: Text(l.completionTruncated, maxLines: 1, style: Theme.of(context).textTheme.bodySmall),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
