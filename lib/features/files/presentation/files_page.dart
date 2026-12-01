import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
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
import '../domain/transfer.dart';
import 'directory_tree.dart';
import 'file_pane.dart';
import 'transfers_panel.dart';

const _idleDelay = Duration(seconds: 30);

/// A late connection request cannot put a dialog over a page the user has left.
class _ActivePrompts implements ConnectPrompts {
  _ActivePrompts(this.delegate, this.active);
  final ConnectPrompts delegate;
  final bool Function() active;

  @override
  Future<TrustChoice> hostKey(HostKeyPrompt prompt) =>
      active() ? delegate.hostKey(prompt) : Future.value(TrustChoice.reject);

  @override
  Future<SecretAnswer?> secret(SecretRequest request) => active() ? delegate.secret(request) : Future.value(null);
}

/// The SFTP page: this computer and a host side by side by default; each column can show either, a column can be added
/// to its right up to four, and any but the last can be closed.
class FilesPage extends ConsumerStatefulWidget {
  const FilesPage({super.key, this.active = true});
  final bool active;

  @override
  ConsumerState<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends ConsumerState<FilesPage> {
  static const _maxPanes = 4;

  /// Narrower than this the pane toolbar no longer fits, so no column is added.
  static const _minPaneWidth = 380.0;
  final _panes = <FileBrowser>[];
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

  /// The first column opens this computer once, unless something was opened there before the page was shown.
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

  void _add(FileBrowser after) => setState(() => _panes.insert(_panes.indexOf(after) + 1, _browser()));

  /// Only the browsing channel goes with the column; its transfers keep running.
  void _close(FileBrowser browser) {
    setState(() => _panes.remove(browser));
    WidgetsBinding.instance.addPostFrameCallback((_) => browser.dispose());
  }

  @override
  void dispose() {
    _idleTimer?.cancel();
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

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final panes = List<FileBrowser>.unmodifiable(_panes);
    return TickerMode(
      enabled: widget.active,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final canAdd = panes.length < _maxPanes && constraints.maxWidth / (panes.length + 1) >= _minPaneWidth;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, browser) in panes.indexed) ...[
                if (i > 0) const VerticalDivider(width: 1),
                Expanded(
                  child: FilePane(
                    key: ObjectKey(browser),
                    browser: browser,
                    panes: panes,
                    pickHost: true,
                    toolbarActions: [
                      if (canAdd)
                        _action(
                          l.addColumn,
                          Icons.vertical_split_outlined,
                          () => _add(browser),
                          const ValueKey('files-add-column'),
                        ),
                      if (panes.length > 1)
                        _action(
                          l.closeColumn,
                          Icons.close,
                          () => _close(browser),
                          const ValueKey('files-close-column'),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          );
        },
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
            icon: const Icon(Icons.sync_alt, size: 16),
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
    const icon = Icon(Icons.swap_vert, size: 16);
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
