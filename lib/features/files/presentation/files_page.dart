import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/popup.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../connections/api.dart';
import '../../hosts/api.dart';
import '../../settings/api.dart';
import '../application/browser.dart';
import '../application/edits.dart';
import '../application/file_systems.dart';
import '../application/transfers.dart';
import '../domain/folder_sync.dart';
import '../domain/transfer.dart';
import 'directory_tree.dart';
import 'file_pane.dart';
import 'folder_sync_panel.dart';
import 'transfers_panel.dart';

const _idleDelay = Duration(seconds: 30);
const _seamButton = 28.0;

/// A late connection request cannot put a dialog over a page the user has left.
class _ActivePrompts implements ConnectPrompts, AuthRetryPrompts {
  _ActivePrompts(this.delegate, this.active);
  final ConnectPrompts delegate;
  final bool Function() active;

  @override
  Future<TrustChoice> hostKey(HostKeyPrompt prompt) =>
      active() ? delegate.hostKey(prompt) : Future.value(TrustChoice.reject);

  @override
  Future<SecretAnswer?> secret(SecretRequest request) => active() ? delegate.secret(request) : Future.value(null);

  @override
  Future<AuthRetryAnswer?> retryAuth(AuthRetryRequest request) {
    if (active() && delegate is AuthRetryPrompts) return (delegate as AuthRetryPrompts).retryAuth(request);
    return Future.value(null);
  }
}

/// The SFTP page starts with two panes and can fill a 2×2 grid.
class FilesPage extends ConsumerStatefulWidget {
  const FilesPage({super.key, this.active = true});
  final bool active;

  @override
  ConsumerState<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends ConsumerState<FilesPage> {
  static const _maxPanes = 4;
  static const _line = WorkspaceSize.divider;
  static const _minWidth = WorkspaceSize.filePaneMinWidth;
  static const _minHeight = WorkspaceSize.filePaneMinHeight;
  final _panes = <FileBrowser>[];
  final _scroll = ScrollController();
  double _topShare = .5, _bottomShare = .5, _rowShare = .5;
  Key? _draggedDivider;

  /// The divider whose sync button is up, by pointer; keyboard focus shows a button by itself.
  Key? _seam;
  Timer? _seamTimer;

  /// The two sides the sync panel opened with, kept until a closed panel has faded out. Each opening has its own
  /// number, so reopening during the fade starts a new panel.
  ({int id, FileBrowser left, FileBrowser? right})? _sync;
  var _syncOpen = false;
  var _started = false;
  Timer? _idleTimer;
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    _panes.addAll([_browser(), _browser()]);
    if (widget.active) _start();
    _idle();
  }

  FileBrowser _browser() => FileBrowser(
    ref.read(connectionManagerProvider),
    showHidden: ref.read(settingsProvider).get(SettingKeys.showHidden),
  );

  /// The first pane opens this computer once, unless something was opened there before the page was shown.
  void _start() {
    _started = true;
    final first = _panes.first;
    if (first.status == BrowserStatus.idle && !first.suspended) first.open(null, const NoPrompts());
  }

  @override
  void didUpdateWidget(FilesPage old) {
    super.didUpdateWidget(old);
    if (old.active == widget.active) return;
    _generation++;
    _idleTimer?.cancel();
    if (widget.active) {
      final gen = _generation;
      final prompts = _ActivePrompts(DialogPrompts(context), () => mounted && widget.active && gen == _generation);
      if (!_started) _start();
      for (final browser in _panes) {
        browser.resume(prompts);
      }
    } else {
      for (final browser in _panes) {
        if (browser.status == BrowserStatus.connecting) browser.suspend();
      }
      _idle();
    }
  }

  void _idle() {
    if (widget.active) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleDelay, () {
      if (!mounted || widget.active) return;
      final released = [for (final browser in _panes) browser.suspend()];
      if (released.contains(false)) _idle();
    });
  }

  void _add(FileBrowser after) {
    if (_panes.length < _maxPanes) setState(() => _panes.insert(_panes.indexOf(after) + 1, _browser()));
  }

  /// Only the browsing channel goes with the pane; its transfers keep running.
  void _close(FileBrowser browser) {
    setState(() => _panes.remove(browser));
    WidgetsBinding.instance.addPostFrameCallback((_) => browser.dispose());
  }

  /// A linked device's files are outside the sync service, so such a pane leaves its side to be chosen.
  SyncEndpoint? _endpoint(FileBrowser? browser) => browser == null || !browser.ready || browser.location != null
      ? null
      : SyncEndpoint(hostId: browser.host?.id, path: browser.path, label: browser.host?.title ?? '');

  void _openSync(FileBrowser left, [FileBrowser? right]) {
    _seamTimer?.cancel();
    setState(() {
      _seam = null;
      _sync = (id: (_sync?.id ?? 0) + 1, left: left, right: right);
      _syncOpen = true;
    });
  }

  void _synced(SyncEndpoint left, SyncEndpoint right) {
    for (final browser in _panes) {
      final at = _endpoint(browser);
      if (at != null && (at.sameLocation(left) || at.sameLocation(right))) unawaited(browser.refresh(quiet: true));
    }
  }

  /// The button waits for the pointer to rest, and stays long enough for it to move from the line onto the button.
  void _hoverSeam(Key key, bool over) {
    _seamTimer?.cancel();
    if (over && _seam == key) return;
    _seamTimer = Timer(Duration(milliseconds: over ? 150 : 200), () {
      if (mounted) setState(() => _seam = over ? key : null);
    });
  }

  @override
  void dispose() {
    _idleTimer?.cancel();
    _seamTimer?.cancel();
    _scroll.dispose();
    for (final browser in _panes) {
      browser.dispose();
    }
    super.dispose();
  }

  Widget _action(String tip, IconData icon, VoidCallback run, Key key) => IconButton(
    key: key,
    tooltip: tip,
    onPressed: run,
    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
    style: IconButton.styleFrom(minimumSize: const Size(28, 28), padding: EdgeInsets.zero),
    icon: Icon(icon, size: 16),
  );

  double _splitAt(double extent, double share, double minimum) => _clampSplit(extent, extent * share, minimum);

  double _clampSplit(double extent, double position, double minimum) {
    final smallest = min(minimum, extent / 2);
    return position.clamp(smallest, extent - smallest);
  }

  /// The divider and, above it, a sync button centred on each of [seams]' stretches.
  List<Widget> _divider({
    required Key key,
    required Rect bounds,
    required Axis axis,
    required double minimum,
    required double Function() share,
    required ValueChanged<double> onResize,
    required List<({Rect span, FileBrowser first, FileBrowser second})> seams,
  }) {
    final across = axis == Axis.horizontal;
    final extent = (across ? bounds.width : bounds.height) - _line;
    final position = _splitAt(extent, share(), minimum);
    const grab = WorkspaceSize.dividerGrab;
    final offset = position - (grab - _line) / 2;
    final growKey = across ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowDown;
    final shrinkKey = across ? LogicalKeyboardKey.arrowLeft : LogicalKeyboardKey.arrowUp;
    double clamp(double next) => _clampSplit(extent, next, minimum);
    void resizeBy(double delta) {
      final current = _splitAt(extent, share(), minimum);
      final next = clamp(current + delta);
      if (next != current) onResize(next / extent);
    }

    void start(DragStartDetails _) => setState(() => _draggedDivider = key);
    void drag(DragUpdateDetails d) => resizeBy(d.primaryDelta!);
    void stop() => setState(() => _draggedDivider = null);

    final line = Positioned(
      key: key,
      left: bounds.left + (across ? offset : 0),
      top: bounds.top + (across ? 0 : offset),
      width: across ? grab : bounds.width,
      height: across ? bounds.height : grab,
      child: Semantics(
        label: AppLocalizations.of(context).resizeFilePanes,
        value: '${position.round()}',
        increasedValue: '${clamp(position + Space.xl).round()}',
        decreasedValue: '${clamp(position - Space.xl).round()}',
        onIncrease: () => resizeBy(Space.xl),
        onDecrease: () => resizeBy(-Space.xl),
        child: MouseRegion(
          cursor: across ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
          onEnter: (_) => _hoverSeam(key, true),
          onExit: (_) => _hoverSeam(key, false),
          child: Focus(
            onKeyEvent: (_, event) {
              if (event is KeyUpEvent) return KeyEventResult.ignored;
              if (event.logicalKey == growKey) {
                resizeBy(Space.xl);
              } else if (event.logicalKey == shrinkKey) {
                resizeBy(-Space.xl);
              } else {
                return KeyEventResult.ignored;
              }
              return KeyEventResult.handled;
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTap: () => onResize(.5),
              onHorizontalDragStart: across ? start : null,
              onHorizontalDragUpdate: across ? drag : null,
              onHorizontalDragEnd: across ? (_) => stop() : null,
              onHorizontalDragCancel: across ? stop : null,
              onVerticalDragStart: across ? null : start,
              onVerticalDragUpdate: across ? null : drag,
              onVerticalDragEnd: across ? null : (_) => stop(),
              onVerticalDragCancel: across ? null : stop,
              child: Builder(
                builder: (context) {
                  final scheme = Theme.of(context).colorScheme;
                  final highlighted = _draggedDivider == key || Focus.of(context).hasFocus;
                  final color = highlighted ? scheme.primary : scheme.outlineVariant;
                  return across ? VerticalDivider(width: grab, color: color) : Divider(height: grab, color: color);
                },
              ),
            ),
          ),
        ),
      ),
    );
    return [
      line,
      for (final (i, (:span, :first, :second)) in seams.indexed)
        Positioned.fromRect(
          key: ValueKey(('files-seam', key, i)),
          rect: Rect.fromCenter(center: span.center, width: _seamButton, height: _seamButton),
          child: _SeamButton(
            key: ValueKey('${(key as ValueKey<String>).value}-sync${i == 0 ? '' : i}'),
            shown: _seam == key && _draggedDivider == null,
            icon: across ? AppIcons.sync_alt : AppIcons.swap_vert,
            onHover: (over) => _hoverSeam(key, over),
            onPressed: () => _openSync(first, second),
            // Dragging from the button still moves the line under it.
            onDragStart: start,
            onDragUpdate: drag,
            onDragEnd: stop,
            axis: axis,
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final panes = List<FileBrowser>.unmodifiable(_panes);
    final hasColumns = panes.length > 1;
    final hasRows = panes.length > 2;
    final hasGrid = panes.length == _maxPanes;
    final sync = _sync;
    final page = LayoutBuilder(
      builder: (context, constraints) {
        final width = max(constraints.maxWidth, hasColumns ? 2 * _minWidth + _line : _minWidth);
        final overflowing = width > constraints.maxWidth;
        final height = max(_line, constraints.maxHeight - (overflowing ? ScrollSize.gutter : 0));
        final topHeight = hasRows ? _splitAt(height - _line, _rowShare, _minHeight) : height;
        final topWidth = _splitAt(width - _line, _topShare, _minWidth);
        final bottomWidth = _splitAt(width - _line, _bottomShare, _minWidth);
        final top = Rect.fromLTWH(0, 0, width, topHeight);
        final bottom = Rect.fromLTRB(0, topHeight + _line, width, height);

        Rect paneBounds(int index) {
          final row = index < 2 ? top : bottom;
          if (index < 2 ? !hasColumns : !hasGrid) return row;
          final split = index < 2 ? topWidth : bottomWidth;
          return index.isEven
              ? Rect.fromLTRB(0, row.top, split, row.bottom)
              : Rect.fromLTRB(split + _line, row.top, width, row.bottom);
        }

        /// The line between two panes, along the length they share.
        Rect gap(int first, int second) {
          final a = paneBounds(first), b = paneBounds(second);
          return first ~/ 2 == second ~/ 2
              ? Rect.fromLTRB(a.right, a.top, b.left, a.bottom)
              : Rect.fromLTRB(max(a.left, b.left), a.bottom, min(a.right, b.right), b.top);
        }

        // Keep the panes as siblings so moving between rows preserves each FilePane's view state.
        final grid = SizedBox(
          width: width,
          height: height,
          // Hover and press ink is painted here, above the page's background image.
          child: Material(
            type: MaterialType.transparency,
            child: Stack(
              children: [
                for (final (i, browser) in panes.indexed)
                  Positioned.fromRect(
                    key: ObjectKey(browser),
                    rect: paneBounds(i),
                    child: FilePane(
                      browser: browser,
                      panes: panes,
                      pickHost: true,
                      toolbarActions: [
                        if (!hasColumns)
                          RaisedControl(
                            child: _action(
                              l.folderSync,
                              AppIcons.sync_alt,
                              () => _openSync(browser),
                              const ValueKey('files-folder-sync'),
                            ),
                          ),
                        if (!hasGrid)
                          _action(l.addFilePane, AppIcons.add, () => _add(browser), const ValueKey('files-add-pane')),
                        if (hasColumns)
                          _action(
                            l.closeFilePane,
                            AppIcons.close,
                            () => _close(browser),
                            const ValueKey('files-close-pane'),
                          ),
                      ],
                    ),
                  ),
                if (hasColumns)
                  ..._divider(
                    key: const ValueKey('files-divider-top'),
                    bounds: top,
                    axis: Axis.horizontal,
                    minimum: _minWidth,
                    share: () => _topShare,
                    onResize: (share) => setState(() => _topShare = share),
                    seams: [(span: gap(0, 1), first: panes[0], second: panes[1])],
                  ),
                if (hasGrid)
                  ..._divider(
                    key: const ValueKey('files-divider-bottom'),
                    bounds: bottom,
                    axis: Axis.horizontal,
                    minimum: _minWidth,
                    share: () => _bottomShare,
                    onResize: (share) => setState(() => _bottomShare = share),
                    seams: [(span: gap(2, 3), first: panes[2], second: panes[3])],
                  ),
                if (hasRows)
                  ..._divider(
                    key: const ValueKey('files-divider-rows'),
                    bounds: Rect.fromLTWH(0, 0, width, height),
                    axis: Axis.vertical,
                    minimum: _minHeight,
                    share: () => _rowShare,
                    onResize: (share) => setState(() => _rowShare = share),
                    seams: [
                      (span: gap(0, 2), first: panes[0], second: panes[2]),
                      (span: gap(1, hasGrid ? 3 : 2), first: panes[1], second: panes[hasGrid ? 3 : 2]),
                    ],
                  ),
              ],
            ),
          ),
        );
        final behavior = ScrollConfiguration.of(context);
        return Scrollbar(
          controller: _scroll,
          thumbVisibility: overflowing,
          notificationPredicate: (n) => n.depth == 0 && n.metrics.axis == Axis.horizontal,
          child: Padding(
            padding: EdgeInsets.only(bottom: overflowing ? ScrollSize.gutter : 0),
            child: ScrollConfiguration(
              behavior: behavior.copyWith(scrollbars: false),
              child: SingleChildScrollView(
                controller: _scroll,
                primary: false,
                scrollDirection: Axis.horizontal,
                child: ScrollConfiguration(behavior: behavior, child: grid),
              ),
            ),
          ),
        );
      },
    );
    const backdrop = BackgroundImageView(slot: BackgroundSlot.app);
    // The panes keep their place and connections under the sync panel.
    final panesPage = PageVisibility(
      key: const ValueKey('files-panes'),
      visible: !_syncOpen,
      backdrop: backdrop,
      child: page,
    );
    return TickerMode(
      enabled: widget.active,
      child: Stack(
        fit: StackFit.expand,
        // The one coming in is painted last and fades in over the other.
        children: [
          if (_syncOpen) panesPage,
          if (sync != null)
            PageVisibility(
              key: ValueKey(('files-sync', sync.id)),
              visible: _syncOpen,
              appear: true,
              backdrop: backdrop,
              onHidden: () => setState(() => _sync = null),
              child: FolderSyncPanel(
                left: _endpoint(sync.left),
                right: _endpoint(sync.right),
                leftHost: sync.left.host,
                rightHost: sync.right?.host,
                onClose: () => setState(() => _syncOpen = false),
                onSynced: _synced,
                promptsBuilder: (context) {
                  final gen = _generation;
                  return _ActivePrompts(DialogPrompts(context), () => mounted && widget.active && gen == _generation);
                },
              ),
            ),
          if (!_syncOpen) panesPage,
        ],
      ),
    );
  }
}

/// The sync button on a divider: out of the way until [shown] or focused.
class _SeamButton extends StatefulWidget {
  const _SeamButton({
    super.key,
    required this.shown,
    required this.icon,
    required this.axis,
    required this.onHover,
    required this.onPressed,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
  });

  final bool shown;
  final IconData icon;
  final Axis axis;
  final ValueChanged<bool> onHover;
  final VoidCallback onPressed, onDragEnd;
  final GestureDragStartCallback onDragStart;
  final GestureDragUpdateCallback onDragUpdate;

  @override
  State<_SeamButton> createState() => _SeamButtonState();
}

class _SeamButtonState extends State<_SeamButton> {
  var _focused = false;

  @override
  Widget build(BuildContext context) {
    final shown = widget.shown || _focused;
    final across = widget.axis == Axis.horizontal;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        opacity: shown ? 1 : 0,
        alwaysIncludeSemantics: true,
        duration: Motion.of(context, Motion.quick),
        child: MouseRegion(
          onEnter: (_) => widget.onHover(true),
          onExit: (_) => widget.onHover(false),
          child: GestureDetector(
            onHorizontalDragStart: across ? widget.onDragStart : null,
            onHorizontalDragUpdate: across ? widget.onDragUpdate : null,
            onHorizontalDragEnd: across ? (_) => widget.onDragEnd() : null,
            onHorizontalDragCancel: across ? widget.onDragEnd : null,
            onVerticalDragStart: across ? null : widget.onDragStart,
            onVerticalDragUpdate: across ? null : widget.onDragUpdate,
            onVerticalDragEnd: across ? null : (_) => widget.onDragEnd(),
            onVerticalDragCancel: across ? null : widget.onDragEnd,
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (focused) => setState(() => _focused = focused),
              // It lies on the panes' text, which frosted glass would let through.
              child: PopupSurface(
                radius: Radii.control,
                frosted: false,
                child: IconButton(
                  tooltip: AppLocalizations.of(context).folderSync,
                  onPressed: widget.onPressed,
                  constraints: const BoxConstraints.tightFor(width: _seamButton, height: _seamButton),
                  style: IconButton.styleFrom(minimumSize: const Size.square(_seamButton), padding: EdgeInsets.zero),
                  icon: Icon(widget.icon, size: 16),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The terminal's side panel: one pane on [host], or this computer when it is null, reopened when the focused
/// pane moves to another target.
class SideFilesPanel extends ConsumerStatefulWidget {
  const SideFilesPanel({
    super.key,
    required this.host,
    this.location,
    this.active = true,
    this.tree = false,
    this.directory,
    this.listing,
    this.toolbarActions = const [],
  });

  /// Null for this computer.
  final Host? host;

  /// A linked terminal's files; takes the place of [host].
  final FileLocation? location;
  final bool active;

  /// Docked below: a directory tree beside the list.
  final bool tree;

  /// The terminal's working directory, which the panel follows while it is open (docs/MODULES.md §4).
  final ValueListenable<String?>? directory;

  /// Bumped after a command that may have changed the files on screen.
  final ValueListenable<int>? listing;

  final List<Widget> toolbarActions;

  @override
  ConsumerState<SideFilesPanel> createState() => _SideFilesPanelState();
}

class _SideFilesPanelState extends ConsumerState<SideFilesPanel> {
  late final FileBrowser _browser = FileBrowser(
    ref.read(connectionManagerProvider),
    showHidden: ref.read(settingsProvider).get(SettingKeys.showHidden),
  );

  static final _followSetting = settingsProvider.select((s) => s.get(SettingKeys.followTerminalDirectory));
  bool get _followEnabled => ref.read(_followSetting);

  /// A host with its own files start directory may name another machine's paths in its terminal, as through a bastion.
  bool get _hostFollows => widget.host?.filesDirectory == null;

  String? _lastDirectory;

  /// Where the terminal went while the browser could not follow yet.
  String? _wanted;
  Timer? _idleTimer;
  var _generation = 0;

  void _attachFollowListeners() {
    widget.directory?.addListener(_follow);
    widget.listing?.addListener(_listingChanged);
  }

  void _detachFollowListeners() {
    widget.directory?.removeListener(_follow);
    widget.listing?.removeListener(_listingChanged);
  }

  @override
  void initState() {
    super.initState();
    if (widget.active && _followEnabled) _attachFollowListeners();
    ref.listenManual(_followSetting, (_, enabled) {
      if (enabled) {
        if (!widget.active) return;
        _attachFollowListeners();
        _follow();
        _listingChanged();
      } else {
        if (widget.active) _detachFollowListeners();
        _lastDirectory = _wanted = null;
        _browser.discardQuietLoads();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) _activate();
    });
    _idle();
  }

  @override
  void didUpdateWidget(SideFilesPanel old) {
    super.didUpdateWidget(old);
    final directoryChanged = !identical(old.directory, widget.directory);
    final listingChanged = !identical(old.listing, widget.listing);
    final hostChanged = old.host?.id != widget.host?.id || old.location?.id != widget.location?.id;
    if (_followEnabled) {
      if (old.active && (!widget.active || directoryChanged)) old.directory?.removeListener(_follow);
      if (old.active && (!widget.active || listingChanged)) old.listing?.removeListener(_listingChanged);
      if (widget.active && (!old.active || directoryChanged)) widget.directory?.addListener(_follow);
      if (widget.active && (!old.active || listingChanged)) widget.listing?.addListener(_listingChanged);
    }
    if (old.active != widget.active || hostChanged) _generation++;
    if (directoryChanged || hostChanged) {
      _lastDirectory = null;
      _wanted = null;
    }
    if (widget.active) _idleTimer?.cancel();
    if (!widget.active) {
      if (hostChanged || _browser.status == BrowserStatus.connecting) _browser.suspend();
      _idle();
    } else if (!old.active || hostChanged) {
      _activate();
    } else if (directoryChanged) {
      _follow();
    }
  }

  void _idle() {
    if (widget.active || (_idleTimer?.isActive ?? false)) return;
    _idleTimer = Timer(_idleDelay, () {
      if (mounted && !widget.active && !_browser.suspend()) _idle();
    });
  }

  Future<void> _activate() async {
    if (!mounted || !widget.active) return;
    final gen = _generation;
    final prompts = _ActivePrompts(DialogPrompts(context), () => mounted && widget.active && gen == _generation);
    final location = widget.location;
    final initialPath = _followEnabled && _hostFollows ? widget.directory?.value : null;
    if (location != null) {
      if (_browser.location?.id != location.id || (_browser.status == BrowserStatus.idle && !_browser.suspended)) {
        _wanted = null;
        await _browser.openLocation(location, at: initialPath);
      } else {
        await _browser.resume(prompts);
      }
    } else if (_browser.host?.id != widget.host?.id || (_browser.status == BrowserStatus.idle && !_browser.suspended)) {
      _wanted = null;
      await _browser.open(widget.host, prompts, at: initialPath);
    } else {
      await _browser.resume(prompts);
    }
    if (mounted && widget.active && gen == _generation) _follow();
  }

  @override
  void dispose() {
    _idleTimer?.cancel();
    _detachFollowListeners();
    _browser.dispose();
    super.dispose();
  }

  /// A finished command may have added, removed or renamed entries; the terminal's own directory is followed by
  /// [_follow], while this re-reads whatever the panel shows when it is still the shell's directory.
  void _listingChanged() {
    if (!mounted || !widget.active || _browser.loading) return;
    if (widget.directory?.value != _browser.path) return;
    _browser.refresh(quiet: true);
  }

  void _follow() {
    if (!mounted || !widget.active || !_followEnabled || !_hostFollows) return;
    final to = widget.directory?.value;
    // Directory probes clear the value while checking, even if the shell never moved.
    if (to == null) return;
    if (to != _lastDirectory) {
      _lastDirectory = to;
      _wanted = to;
    }
    _catchUp();
  }

  void _catchUp() {
    final to = _wanted;
    if (to == null || !mounted || !widget.active || !_browser.ready || _browser.path.isEmpty) return;
    _wanted = null;
    if (to != _browser.path) _browser.go(to, quiet: true);
  }

  @override
  Widget build(BuildContext context) => TickerMode(
    enabled: widget.active,
    child: FilePane(
      browser: _browser,
      sidebar: widget.tree ? DirectoryTree(browser: _browser) : null,
      toolbarActions: [
        if (widget.directory != null && _hostFollows)
          AppIconToggle(
            size: 28,
            icon: Icon(AppIcons.sync_alt, size: 16),
            tooltip: AppLocalizations.of(context).followTerminalDirectory,
            value: ref.watch(_followSetting),
            onChanged: (enabled) =>
                ref.read(settingsProvider.notifier).set(SettingKeys.followTerminalDirectory, enabled),
          ),
        ...widget.toolbarActions,
      ],
    ),
  );
}

/// The transfer queue and edits as a popover under [anchor]; closing it leaves transfers running. Without an
/// anchor (the palette) it opens at the title bar's right edge, where the button is.
Future<void> showTransfers(BuildContext context, {Rect? anchor}) async {
  final viewport = Navigator.of(context).context.findRenderObject()! as RenderBox;
  final container = ProviderScope.containerOf(context, listen: false);
  container.read(_noticeProvider.notifier).seen();
  await showAnchoredPopup<void>(
    context: context,
    anchor: anchor ?? anchorAt(viewport.localToGlobal(Offset(viewport.size.width, WorkspaceSize.titleBar))),
    width: WorkspaceSize.flyoutWide,
    maxHeight: 520,
    builder: (_) => const PopupSurface(padding: EdgeInsets.all(Space.md), child: TransfersPanel()),
  );
  // What ended while the list was open has been seen.
  container.read(_noticeProvider.notifier).seen();
}

/// What ended since the transfer list was last opened; a failure outranks a success.
enum _Notice { none, done, failed }

final _noticeProvider = NotifierProvider<_TransferNotice, _Notice>(_TransferNotice.new);

class _TransferNotice extends Notifier<_Notice> {
  @override
  _Notice build() {
    ref.listen(transfersProvider, (before, now) {
      final running = {
        for (final t in before ?? const <Transfer>[])
          if (t.state.active) t.id,
      };
      for (final t in now) {
        if (!running.contains(t.id) || t.state.active || t.state == TransferState.cancelled) continue;
        _raise(t.state == TransferState.completed ? _Notice.done : _Notice.failed);
      }
    });
    ref.listen(editsProvider, (before, now) {
      final was = {for (final e in before ?? const <ExternalEdit>[]) e.id: e.state};
      for (final e in now) {
        final prior = was[e.id];
        if (prior == e.state && was.containsKey(e.id)) continue;
        if (e.state == EditState.conflict || e.state == EditState.failed) {
          _raise(_Notice.failed);
        } else if (e.state == EditState.clean && (prior == null || prior == EditState.uploading)) {
          _raise(_Notice.done);
        }
      }
    });
    return _Notice.none;
  }

  void _raise(_Notice notice) {
    if (notice.index > state.index) state = notice;
  }

  void seen() => state = _Notice.none;
}

/// The title-bar button: how much is moving, else a dot for what ended unseen.
class TransfersButton extends ConsumerWidget {
  const TransfersButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final active =
        ref.watch(transfersProvider.select((ts) => ts.where((t) => t.state.active).length)) +
        ref.watch(editProgressProvider.select((p) => p.length));
    final notice = ref.watch(_noticeProvider);
    final icon = Icon(AppIcons.swap_vert, size: 16);
    return IconButton(
      tooltip: l.transfers,
      onPressed: () => showTransfers(context, anchor: anchorOf(context)),
      icon: active > 0
          ? Badge(label: Text('$active'), child: icon)
          : Badge(
              isLabelVisible: notice != _Notice.none,
              backgroundColor: notice == _Notice.failed ? scheme.error : scheme.primary,
              child: icon,
            ),
    );
  }
}
