import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/format.dart';
import '../../../design/menu.dart';
import '../../../design/popup.dart';
import '../../../design/privacy.dart';
import '../../../design/text_prompt.dart';
import '../../../design/theme.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/ids.dart';
import '../../../l10n/app_localizations.dart';
import '../../connections/api.dart';
import '../../hosts/api.dart';
import '../application/browser.dart';
import '../application/folder_sync.dart';
import '../domain/folder_sync.dart';
import 'directory_tree.dart';
import 'file_text.dart';

/// The rows the toolbar can show or hide.
enum _Show { leftOnly, different, rightOnly, equal }

_Show _showOf(SyncDiffKind kind) => switch (kind) {
  SyncDiffKind.leftOnly => _Show.leftOnly,
  SyncDiffKind.rightOnly => _Show.rightOnly,
  SyncDiffKind.unchanged => _Show.equal,
  _ => _Show.different,
};

/// A table row: a folder heading when [item] is null, else one file or empty folder.
typedef _TableRow = ({String folder, SyncItem? item});

const _middle = 48.0;
const _barHeight = 44.0;

/// Two folders side by side, compared and synced in place on the SFTP page (docs/UI.md §4).
class FolderSyncPanel extends ConsumerStatefulWidget {
  const FolderSyncPanel({
    super.key,
    this.left,
    this.right,
    this.leftHost,
    this.rightHost,
    required this.onClose,
    this.onSynced,
    this.promptsBuilder,
  });

  /// Null for a side still to be chosen; an empty path asks only for the folder.
  final SyncEndpoint? left, right;
  final Host? leftHost, rightHost;
  final VoidCallback onClose;
  final void Function(SyncEndpoint left, SyncEndpoint right)? onSynced;
  final ConnectPrompts Function(BuildContext context)? promptsBuilder;

  @override
  ConsumerState<FolderSyncPanel> createState() => _FolderSyncPanelState();
}

class _FolderSyncPanelState extends ConsumerState<FolderSyncPanel> {
  late SyncEndpoint? _left = widget.left, _right = widget.right;
  late Host? _leftHost = widget.leftHost, _rightHost = widget.rightHost;
  String? _activeProfileId;

  SyncMode _mode = SyncMode.twoWay;
  SyncCompareBy _compare = SyncCompareBy.sizeAndMtime;
  SyncExclusions _exclusions = SyncExclusions.defaults;
  final _show = {_Show.leftOnly, _Show.different, _Show.rightOnly};

  bool _scanning = false, _running = false;
  CancellationToken? _cancel;
  // Progress arrives per chunk, so only the bottom bar listens to it.
  final _scanProgress = ValueNotifier(const SyncScanProgress(leftEntries: 0, rightEntries: 0));
  final _runProgress = ValueNotifier<SyncRunProgress?>(null);
  SyncComparison? _comparison;
  SyncRunResult? _result;
  Object? _error;

  var _selected = <String>{};
  String? _anchor;
  SyncPlan? _rowsOf;
  var _rows = const <_TableRow>[];

  bool get _busy => _scanning || _running;

  static bool _chosen(SyncEndpoint? e) => e != null && e.path.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    if (!_chosen(_left) || !_chosen(_right)) return;
    _adoptMatchingFavorite();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_compareNow());
    });
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _scanProgress.dispose();
    _runProgress.dispose();
    super.dispose();
  }

  static SyncMode _mirrored(SyncMode mode) => switch (mode) {
    SyncMode.leftToRight => SyncMode.rightToLeft,
    SyncMode.rightToLeft => SyncMode.leftToRight,
    SyncMode.twoWay => SyncMode.twoWay,
  };

  void _adoptMatchingFavorite() {
    _activeProfileId = null;
    if (!_chosen(_left) || !_chosen(_right)) return;
    final matched = ref.read(folderSyncsProvider.notifier).findForEndpoints(_left!, _right!);
    if (matched == null) return;
    _activeProfileId = matched.id;
    _mode = matched.matchesExactOrder(_left!, _right!) ? matched.mode : _mirrored(matched.mode);
    _compare = matched.compare;
    _exclusions = matched.exclusions;
  }

  bool _profileDirty(FolderSyncProfile profile) {
    final mode = profile.matchesExactOrder(_left!, _right!) ? profile.mode : _mirrored(profile.mode);
    return _mode != mode || _compare != profile.compare || _exclusions != profile.exclusions;
  }

  Host? _resolveHost(HostId? id, Host? cached) {
    if (id == null) return null;
    if (cached != null && cached.id == id) return cached;
    return ref.read(hostsProvider.notifier).byId(id);
  }

  ConnectPrompts _prompts() => widget.promptsBuilder?.call(context) ?? DialogPrompts(context);

  /// Drops what belonged to the previous pair of folders.
  void _reset() {
    _cancel?.cancel();
    _scanning = false;
    _comparison = null;
    _result = null;
    _error = null;
    _selected = {};
    _anchor = null;
  }

  void _setSide({required bool left, required SyncEndpoint endpoint, Host? host}) {
    if (_running) return;
    setState(() {
      _reset();
      if (left) {
        _left = endpoint;
        _leftHost = host;
      } else {
        _right = endpoint;
        _rightHost = host;
      }
      _adoptMatchingFavorite();
    });
    unawaited(_compareNow());
  }

  /// [result] stays up through the comparison that follows its run, so failed rows keep their reason.
  Future<void> _compareNow({SyncRunResult? result}) async {
    final left = _left, right = _right;
    if (!_chosen(left) || !_chosen(right) || _running) return;
    _cancel?.cancel();
    final leftHost = _resolveHost(left!.hostId, _leftHost);
    final rightHost = _resolveHost(right!.hostId, _rightHost);
    if ((left.hostId != null && leftHost == null) || (right.hostId != null && rightHost == null)) {
      setState(() {
        _reset();
        _error = const _HostMissingError();
      });
      return;
    }
    final token = CancellationToken();
    _scanProgress.value = const SyncScanProgress(leftEntries: 0, rightEntries: 0);
    setState(() {
      _cancel = token;
      _scanning = true;
      _error = null;
      _result = result;
    });
    try {
      final comparison = await ref
          .read(folderSyncServiceProvider)
          .compare(
            left: left,
            right: right,
            leftHost: leftHost,
            rightHost: rightHost,
            mode: _mode,
            compare: _compare,
            exclusions: _exclusions,
            prompts: _prompts(),
            cancel: token,
            onProgress: (progress) {
              if (mounted && !token.isCancelled) _scanProgress.value = progress;
            },
          );
      if (!mounted || token.isCancelled) return;
      setState(() {
        _scanning = false;
        // The direction or criterion may have changed during the scan.
        _comparison = comparison.replan(mode: _mode, compare: _compare);
        _selected = {};
        _anchor = null;
      });
    } on Object catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() {
        _reset();
        _error = e;
      });
    } finally {
      if (identical(_cancel, token)) _cancel = null;
    }
  }

  Future<void> _syncNow() async {
    final left = _left, right = _right, comparison = _comparison;
    if (left == null || right == null || comparison == null || comparison.plan.actionCount == 0 || _busy) return;
    if (comparison.plan.deleteCount > 0) {
      final ok = await _confirmDeletes(comparison.plan);
      if (!ok || !mounted || _busy || !identical(comparison, _comparison)) return;
    }
    final token = CancellationToken();
    _runProgress.value = null;
    setState(() {
      _cancel = token;
      _running = true;
      _error = null;
      _result = null;
    });
    SyncRunResult? result;
    try {
      result = await ref
          .read(folderSyncServiceProvider)
          .execute(
            left: left,
            leftRoot: comparison.leftRoot,
            right: right,
            rightRoot: comparison.rightRoot,
            leftHost: _resolveHost(left.hostId, _leftHost),
            rightHost: _resolveHost(right.hostId, _rightHost),
            plan: comparison.plan,
            prompts: _prompts(),
            cancel: token,
            onProgress: (progress) {
              if (mounted) _runProgress.value = progress;
            },
          );
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (identical(_cancel, token)) _cancel = null;
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _result = result;
    });
    if (result == null) return;
    if (_activeProfileId case final id? when !result.cancelled && !result.hasFailures) {
      unawaited(ref.read(folderSyncsProvider.notifier).markSynced(id, DateTime.now()));
    }
    widget.onSynced?.call(left, right);
    await _compareNow(result: result);
  }

  Future<bool> _confirmDeletes(SyncPlan plan) async {
    final l = AppLocalizations.of(context);
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(
          [
            if (plan.deleteLeftCount > 0) l.folderSyncDeleteLeft(plan.deleteLeftCount),
            if (plan.deleteRightCount > 0) l.folderSyncDeleteRight(plan.deleteRightCount),
          ].join('\n'),
        ),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(
            key: const ValueKey('sync-confirm-delete'),
            style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.folderSyncStart),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  void _stop() {
    _cancel?.cancel();
    // A run ends by itself once the file in flight is cleaned up; a scan has nothing to clean up.
    if (_scanning) setState(() => _scanning = false);
  }

  void _loadFavorite(FolderSyncProfile profile) {
    if (_running) return;
    setState(() {
      _reset();
      _activeProfileId = profile.id;
      _left = profile.left;
      _right = profile.right;
      _leftHost = _rightHost = null;
      _mode = profile.mode;
      _compare = profile.compare;
      _exclusions = profile.exclusions;
    });
    unawaited(_compareNow());
  }

  String _defaultFavoriteName(AppLocalizations l) {
    String side(SyncEndpoint e, Host? host) {
      final style = e.isLocal && e.path.contains(r'\') ? PathStyle.windows : PathStyle.posix;
      final leaf = style.name(e.path);
      final name = leaf.isEmpty ? e.path : leaf;
      return e.isLocal ? name : '${_resolveHost(e.hostId, host)?.title ?? e.label}:$name';
    }

    return '${side(_left!, _leftHost)} ↔ ${side(_right!, _rightHost)}';
  }

  Future<String?> _askName(String title, String initial) {
    final l = AppLocalizations.of(context);
    return showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: title,
        initial: initial,
        hint: l.folderSyncFavoriteName,
        validate: (v) => v.trim().isEmpty ? l.folderSyncFavoriteName : null,
      ),
    );
  }

  Future<void> _saveFavorite() async {
    final l = AppLocalizations.of(context);
    final left = _left!, right = _right!;
    final name = await _askName(l.folderSyncSaveFavorite, _defaultFavoriteName(l));
    if (name == null || name.trim().isEmpty || !mounted) return;
    final profile = FolderSyncProfile(
      id: newId(),
      name: name.trim(),
      left: left,
      right: right,
      mode: _mode,
      compare: _compare,
      exclusions: _exclusions,
    );
    final saved = await ref.read(folderSyncsProvider.notifier).save(profile);
    if (!mounted) return;
    if (saved) {
      setState(() => _activeProfileId = profile.id);
    } else {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(l.errTooMany(FolderSyncStore.maxProfiles))));
    }
  }

  void _updateFavorite(FolderSyncProfile profile) => unawaited(
    ref
        .read(folderSyncsProvider.notifier)
        .save(profile.copyWith(left: _left, right: _right, mode: _mode, compare: _compare, exclusions: _exclusions)),
  );

  Future<void> _renameFavorite(FolderSyncProfile profile) async {
    final name = await _askName(AppLocalizations.of(context).folderSyncRenameFavorite, profile.name);
    if (name == null || name.trim().isEmpty || !mounted) return;
    await ref.read(folderSyncsProvider.notifier).save(profile.copyWith(name: name.trim()));
  }

  void _replan({SyncMode? mode, SyncCompareBy? compare}) => setState(() {
    _mode = mode ?? _mode;
    _compare = compare ?? _compare;
    _comparison = _comparison?.replan(mode: _mode, compare: _compare);
  });

  Future<void> _editExclusions(BuildContext anchor) async {
    var next = _exclusions;
    await showAnchoredPopup<void>(
      context: context,
      anchor: anchorOf(anchor),
      width: WorkspaceSize.flyout,
      builder: (_) => _ExclusionsEditor(initial: next, onChanged: (value) => next = value),
    );
    if (!mounted || next == _exclusions || _running) return;
    setState(() => _exclusions = next);
    unawaited(_compareNow());
  }

  void _act(Set<String> paths, SyncAction? action) {
    final comparison = _comparison;
    if (comparison == null || _busy) return;
    setState(() => _comparison = comparison.withPlan(comparison.plan.withActions(paths, action)));
  }

  /// The next action this item allows. On a selected row the whole selection follows.
  void _cycle(SyncItem item) {
    final actions = [
      if (item.canCopyToRight) SyncAction.copyToRight,
      if (item.canCopyToLeft) SyncAction.copyToLeft,
      if (item.canDelete) SyncAction.delete,
      SyncAction.skip,
    ];
    final next = actions[(actions.indexOf(item.action) + 1) % actions.length];
    _act(_selected.contains(item.relPath) ? _selected : {item.relPath}, next);
  }

  List<String> _pathsUnder(String folder) => [
    for (final row in _rows)
      if (row.item != null && row.folder == folder) row.item!.relPath,
  ];

  void _select(_TableRow row) {
    final keys = HardwareKeyboard.instance;
    final paths = row.item == null ? _pathsUnder(row.folder) : [row.item!.relPath];
    setState(() {
      if (keys.isShiftPressed && _anchor != null) {
        final order = [
          for (final r in _rows)
            if (r.item != null) r.item!.relPath,
        ];
        final from = order.indexOf(_anchor!);
        final to = order.indexOf(paths.last);
        if (from >= 0 && to >= 0) {
          _selected = order.sublist(from < to ? from : to, (from < to ? to : from) + 1).toSet();
          return;
        }
      }
      if (keys.isControlPressed || keys.isMetaPressed) {
        _selected = _selected.containsAll(paths) ? _selected.difference(paths.toSet()) : {..._selected, ...paths};
      } else {
        _selected = paths.toSet();
      }
      _anchor = paths.first;
    });
  }

  Future<void> _menu(_TableRow row, Offset position) async {
    final paths = row.item == null ? _pathsUnder(row.folder) : [row.item!.relPath];
    if (!_selected.containsAll(paths)) {
      setState(() {
        _selected = paths.toSet();
        _anchor = paths.first;
      });
    }
    final plan = _comparison?.plan;
    if (plan == null || _busy) return;
    final targets = [
      for (final item in plan.items)
        if (_selected.contains(item.relPath)) item,
    ];
    if (targets.isEmpty) return;
    final l = AppLocalizations.of(context);
    final picked = await showAppMenu<(SyncAction?,)>(
      context: context,
      anchor: anchorAt(position),
      items: [
        AppMenuItem(
          value: (SyncAction.copyToRight,),
          label: l.folderSyncCopyToRight,
          icon: AppIcons.arrow_forward,
          enabled: targets.any((i) => i.canCopyToRight),
        ),
        AppMenuItem(
          value: (SyncAction.copyToLeft,),
          label: l.folderSyncCopyToLeft,
          icon: AppIcons.arrow_back,
          enabled: targets.any((i) => i.canCopyToLeft),
        ),
        AppMenuItem(
          value: (SyncAction.delete,),
          label: l.delete,
          icon: AppIcons.close,
          enabled: targets.any((i) => i.canDelete),
        ),
        AppMenuItem(value: (SyncAction.skip,), label: l.folderSyncSkip, icon: AppIcons.block),
        const AppMenuDivider(),
        AppMenuItem(
          value: (null,),
          label: l.folderSyncRestoreDefault,
          enabled: targets.any((i) => i.action != i.defaultAction),
        ),
      ],
    );
    if (picked != null && mounted) _act(_selected, picked.$1);
  }

  void _toggleShow(_Show show, bool on) => setState(() {
    on ? _show.add(show) : _show.remove(show);
    _rowsOf = null;
    _selected = {};
    _anchor = null;
  });

  /// Files of the root first, then each folder under its heading.
  List<_TableRow> _tableRows(SyncPlan plan) {
    if (identical(plan, _rowsOf)) return _rows;
    _rowsOf = plan;
    final folders = <String, List<SyncItem>>{};
    for (final item in [...plan.items, if (_show.contains(_Show.equal)) ...plan.unchanged]) {
      if (!_show.contains(_showOf(item.kind))) continue;
      (folders[item.segments.take(item.segments.length - 1).join('/')] ??= []).add(item);
    }
    final names = folders.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return _rows = [
      for (final folder in names) ...[
        if (folder.isNotEmpty) (folder: folder, item: null),
        for (final item in folders[folder]!..sort((a, b) => a.relPath.compareTo(b.relPath)))
          (folder: folder, item: item),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final favorites = ref.watch(folderSyncsProvider);
    final line = Divider(height: 1, color: Theme.of(context).colorScheme.outlineVariant);
    return Material(
      type: MaterialType.transparency,
      child: LayoutBuilder(
        builder: (context, box) {
          final half = (box.maxWidth - 2 * Space.md - _middle) / 2;
          final columns = (size: half >= 380, modified: half >= 270);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _toolbar(l, favorites),
              line,
              _sides(l),
              Expanded(child: _body(l, favorites, columns)),
              line,
              _bottomBar(l),
            ],
          );
        },
      ),
    );
  }

  Widget _iconButton(Key key, String tip, IconData icon, VoidCallback? run) => IconButton(
    key: key,
    tooltip: tip,
    onPressed: run,
    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
    style: IconButton.styleFrom(minimumSize: const Size(28, 28), padding: EdgeInsets.zero),
    icon: Icon(icon, size: 16),
  );

  Widget _toolbar(AppLocalizations l, List<FolderSyncProfile> favorites) {
    final scheme = Theme.of(context).colorScheme;
    final ready = _chosen(_left) && _chosen(_right);
    Widget toggle(_Show show, String mark, String tip) => Padding(
      padding: const EdgeInsets.only(right: Space.xs),
      child: AppIconToggle(
        key: ValueKey('sync-show-${show.name}'),
        size: 28,
        icon: Text(
          mark,
          style: TextStyle(fontSize: 15, height: 1, fontWeight: FontWeight.w600, color: scheme.primary),
        ),
        tooltip: tip,
        value: _show.contains(show),
        onChanged: (on) => _toggleShow(show, on),
      ),
    );
    final exclusions =
        _exclusions.builtinFolders.length + _exclusions.customFolders.length + _exclusions.fileTypes.length;
    return SizedBox(
      height: _barHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  RaisedControl(
                    child: _iconButton(
                      const ValueKey('sync-recompare'),
                      l.folderSyncCompare,
                      AppIcons.refresh,
                      ready && !_busy ? () => unawaited(_compareNow()) : null,
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  toggle(_Show.leftOnly, '→', l.folderSyncShowLeftOnly),
                  toggle(_Show.different, '≠', l.folderSyncShowDifferent),
                  toggle(_Show.rightOnly, '←', l.folderSyncShowRightOnly),
                  toggle(_Show.equal, '=', l.folderSyncShowEqual),
                  const SizedBox(width: Space.xs),
                  Flexible(
                    child: AppMenuButton<SyncCompareBy>(
                      key: const ValueKey('sync-compare-by'),
                      enabled: !_running,
                      onSelected: (value) => _replan(compare: value),
                      items: () => [
                        for (final (value, label) in [
                          (SyncCompareBy.sizeAndMtime, l.folderSyncCompareSizeTime),
                          (SyncCompareBy.sizeOnly, l.folderSyncCompareSizeOnly),
                        ])
                          AppMenuItem(value: value, label: label, checked: value == _compare),
                      ],
                      child: _DropLabel(
                        _compare == SyncCompareBy.sizeOnly ? l.folderSyncCompareSizeOnly : l.folderSyncCompareSizeTime,
                      ),
                    ),
                  ),
                  Flexible(
                    child: Builder(
                      builder: (context) => InkWell(
                        key: const ValueKey('sync-exclusions-toggle'),
                        borderRadius: BorderRadius.circular(Radii.control),
                        onTap: _running ? null : () => unawaited(_editExclusions(context)),
                        child: _DropLabel(l.folderSyncExclusions(exclusions)),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 200),
              child: _favoritesMenu(l, favorites, ready),
            ),
            const SizedBox(width: Space.xs),
            RaisedControl(
              child: _iconButton(
                const ValueKey('sync-close'),
                l.close,
                AppIcons.close,
                _running ? null : widget.onClose,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _favoritesMenu(AppLocalizations l, List<FolderSyncProfile> favorites, bool ready) {
    final active = favorites.where((p) => p.id == _activeProfileId).firstOrNull;
    return AppMenuButton<VoidCallback>(
      key: const ValueKey('sync-favorites-menu'),
      enabled: !_running,
      onSelected: (run) => run(),
      items: () => [
        for (final profile in favorites)
          AppMenuItem(
            value: () => _loadFavorite(profile),
            label: PrivacyScope.mask(context, profile.name),
            checked: profile.id == _activeProfileId,
          ),
        if (favorites.isNotEmpty) const AppMenuDivider(),
        if (active == null)
          AppMenuItem(
            value: () => unawaited(_saveFavorite()),
            label: l.folderSyncSaveFavorite,
            icon: AppIcons.bookmark_add_outlined,
            enabled: ready,
          )
        else ...[
          if (_profileDirty(active))
            AppMenuItem(
              value: () => _updateFavorite(active),
              label: l.folderSyncUpdateFavorite,
              icon: AppIcons.bookmark_add_outlined,
            ),
          AppMenuItem(
            value: () => unawaited(_renameFavorite(active)),
            label: l.folderSyncRenameFavorite,
            icon: AppIcons.drive_file_rename_outline,
          ),
          AppMenuItem(
            value: () {
              unawaited(ref.read(folderSyncsProvider.notifier).delete(active.id));
              setState(() => _activeProfileId = null);
            },
            label: l.folderSyncDeleteFavorite,
            icon: AppIcons.delete_outline,
            destructive: true,
          ),
        ],
      ],
      child: _DropLabel(
        active == null ? l.folderSyncFavorites : PrivacyScope.mask(context, active.name),
        icon: active == null ? AppIcons.bookmark_border : AppIcons.bookmark,
        tint: active == null ? null : Theme.of(context).colorScheme.primary,
      ),
    );
  }

  Widget _sides(AppLocalizations l) {
    final scheme = Theme.of(context).colorScheme;
    IconData arrow(SyncMode mode) => switch (mode) {
      SyncMode.twoWay => AppIcons.sync_alt,
      SyncMode.leftToRight => AppIcons.arrow_forward,
      SyncMode.rightToLeft => AppIcons.arrow_back,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
      child: Row(
        children: [
          Expanded(child: _side(l, left: true)),
          SizedBox(
            width: _middle,
            child: Center(
              child: AppMenuButton<SyncMode>(
                key: const ValueKey('sync-mode'),
                enabled: !_running,
                minWidth: 0,
                onSelected: (mode) => _replan(mode: mode),
                items: () => [
                  for (final (mode, label) in [
                    (SyncMode.twoWay, l.folderSyncTwoWay),
                    (SyncMode.leftToRight, l.folderSyncLeftToRight),
                    (SyncMode.rightToLeft, l.folderSyncRightToLeft),
                  ])
                    AppMenuItem(value: mode, label: label, icon: arrow(mode), checked: mode == _mode),
                ],
                child: SizedBox(
                  height: WorkspaceSize.control,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(arrow(_mode), size: 18, color: scheme.primary),
                      Icon(AppIcons.expand_more, size: 12, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Expanded(child: _side(l, left: false)),
        ],
      ),
    );
  }

  Widget _side(AppLocalizations l, {required bool left}) {
    final scheme = Theme.of(context).colorScheme;
    final name = left ? 'left' : 'right';
    final endpoint = left ? _left : _right;
    final host = endpoint == null ? null : _resolveHost(endpoint.hostId, left ? _leftHost : _rightHost);
    final hosts = sortHosts(ref.watch(hostsProvider), recent: true);
    final title = endpoint == null
        ? '—'
        : endpoint.isLocal
        ? l.thisComputer
        : PrivacyScope.mask(context, host?.title ?? endpoint.label);

    Future<void> browse(BuildContext anchor, HostId? hostId, Host? target, String path) async {
      final picked = await showAnchoredPopup<String>(
        context: context,
        anchor: anchorOf(anchor),
        width: WorkspaceSize.toolPanel,
        builder: (_) => _FolderPicker(host: target, path: path, prompts: _prompts()),
      );
      if (picked == null || !mounted) return;
      _setSide(
        left: left,
        endpoint: SyncEndpoint(hostId: hostId, path: picked, label: target?.title ?? ''),
        host: target,
      );
    }

    return Builder(
      builder: (anchor) => Container(
        height: WorkspaceSize.control,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(Radii.control),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: AppMenuButton<Host?>(
                key: ValueKey('sync-host-$name'),
                enabled: !_running,
                // Another machine has other folders, so choosing one goes on to its folders.
                onSelected: (picked) {
                  _setSide(
                    left: left,
                    endpoint: SyncEndpoint(hostId: picked?.id, path: '', label: picked?.title ?? ''),
                    host: picked,
                  );
                  unawaited(browse(anchor, picked?.id, picked, picked?.filesDirectory ?? ''));
                },
                items: () => [
                  AppMenuItem(
                    value: null,
                    label: l.thisComputer,
                    icon: AppIcons.computer,
                    checked: endpoint?.isLocal ?? false,
                  ),
                  for (final h in hosts)
                    AppMenuItem(
                      value: h,
                      label: PrivacyScope.mask(context, h.title),
                      icon: AppIcons.dns_outlined,
                      checked: endpoint != null && endpoint.hostId == h.id,
                    ),
                ],
                child: _DropLabel(
                  title,
                  icon: endpoint?.isLocal ?? false ? AppIcons.computer : AppIcons.dns_outlined,
                  strong: true,
                ),
              ),
            ),
            VerticalDivider(width: 1, color: scheme.outlineVariant),
            Expanded(
              child: _PathField(
                key: ValueKey('sync-path-$name'),
                path: endpoint?.path ?? '',
                hint: l.chooseFolder,
                mask: endpoint?.isLocal ?? false,
                enabled: endpoint != null && !_running,
                onSubmitted: (path) => _setSide(
                  left: left,
                  endpoint: endpoint!.copyWith(path: path),
                  host: host,
                ),
              ),
            ),
            _iconButton(
              ValueKey('sync-browse-$name'),
              l.chooseFolder,
              AppIcons.folder_open,
              endpoint == null || _running || (!endpoint.isLocal && host == null)
                  ? null
                  : () => unawaited(browse(anchor, endpoint.hostId, host, endpoint.path)),
            ),
            const SizedBox(width: 2),
          ],
        ),
      ),
    );
  }

  String _errorText(AppLocalizations l, Object error) => switch (error) {
    _HostMissingError() => l.folderSyncHostMissing,
    ConnectError() => l.errConnect(''),
    _ => fileError(l, error),
  };

  Widget _body(AppLocalizations l, List<FolderSyncProfile> favorites, ({bool size, bool modified}) columns) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (!_chosen(_left) || !_chosen(_right)) return _favoritesList(favorites);
    final plan = _comparison?.plan;
    if (plan == null) {
      final error = _error;
      if (error == null) return const SizedBox.shrink();
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.error_outline_rounded, size: 28, color: scheme.error),
            const SizedBox(height: Space.sm),
            Text(_errorText(l, error)),
          ],
        ),
      );
    }
    final rows = _tableRows(plan);
    if (rows.isEmpty && plan.items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.check_circle_outline, size: 28, color: BrandPalette.of(context).success),
            const SizedBox(height: Space.sm),
            Text(l.folderSyncUpToDate),
          ],
        ),
      );
    }
    final failures = {for (final f in _result?.failures ?? const <SyncItemFailure>[]) f.relPath: f};
    final head = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    return Column(
      children: [
        SizedBox(
          height: 24,
          child: _SplitRow(
            columns: columns,
            leftName: Text(l.colName, style: head),
            leftSize: Text(l.colSize, style: head),
            leftModified: Text(l.colModified, style: head),
            rightName: Text(l.colName, style: head),
            rightSize: Text(l.colSize, style: head),
            rightModified: Text(l.colModified, style: head),
          ),
        ),
        Divider(height: 1, color: scheme.outlineVariant),
        Expanded(
          child: ListView.builder(
            itemExtent: WorkspaceSize.treeRow,
            itemCount: rows.length,
            itemBuilder: (context, i) => _row(l, rows[i], columns, failures),
          ),
        ),
      ],
    );
  }

  Widget _row(
    AppLocalizations l,
    _TableRow row,
    ({bool size, bool modified}) columns,
    Map<String, SyncItemFailure> failures,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final item = row.item;
    final Widget content;
    if (item == null) {
      content = Ink(
        color: scheme.onSurface.withValues(alpha: .04),
        padding: const EdgeInsets.symmetric(horizontal: Space.md),
        child: Row(
          children: [
            Icon(AppIcons.folder, size: 15, color: scheme.primary),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Text(
                row.folder,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );
    } else {
      final failure = failures[item.relPath];
      final tone = switch (item.kind) {
        _ when item.action == SyncAction.delete => palette.danger,
        SyncDiffKind.leftOnly || SyncDiffKind.rightOnly => palette.success,
        SyncDiffKind.leftNewer || SyncDiffKind.rightNewer => palette.info,
        SyncDiffKind.conflict => palette.warning,
        SyncDiffKind.typeConflict || SyncDiffKind.caseConflict => palette.danger,
        SyncDiffKind.unchanged => scheme.onSurfaceVariant,
      };
      final ink = readableColor(tone, scheme.surface, 4.5);
      final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
      Widget? name(FileEntry? entry) => entry == null
          ? null
          : Row(
              children: [
                Icon(
                  entry.isDir ? AppIcons.folder_outlined : AppIcons.insert_drive_file_outlined,
                  size: 14,
                  color: ink,
                ),
                const SizedBox(width: Space.sm),
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: ink),
                  ),
                ),
              ],
            );
      Widget? size(FileEntry? entry) =>
          entry == null || entry.isDir ? null : Text(formatSize(entry.size), maxLines: 1, style: muted);
      Widget? modified(FileEntry? entry) => entry == null
          ? null
          : Text(formatTime(entry.modified), maxLines: 1, overflow: TextOverflow.ellipsis, style: muted);
      content = _SplitRow(
        columns: columns,
        leftName: name(item.left),
        leftSize: size(item.left),
        leftModified: modified(item.left),
        middle: _action(l, item, ink, failure),
        rightName: name(item.right),
        rightSize: size(item.right),
        rightModified: modified(item.right),
      );
    }
    final selected = item == null
        ? _selected.isNotEmpty && _selected.containsAll(_pathsUnder(row.folder))
        : _selected.contains(item.relPath);
    return ListRowSurface(
      key: ValueKey(item == null ? 'sync-folder-${row.folder}' : 'sync-row-${item.relPath}'),
      selected: selected,
      child: InkWell(
        onTap: () => _select(row),
        onSecondaryTapUp: (d) => unawaited(_menu(row, d.globalPosition)),
        child: content,
      ),
    );
  }

  Widget _action(AppLocalizations l, SyncItem item, Color ink, SyncItemFailure? failure) {
    final scheme = Theme.of(context).colorScheme;
    if (item.kind == SyncDiffKind.unchanged) {
      return Text('=', style: TextStyle(color: scheme.onSurfaceVariant));
    }
    final skipped = item.action == SyncAction.skip;
    final tip = failure != null
        ? fileErrorCode(l, failure.code)
        : switch ((item.action, item.kind)) {
            (SyncAction.copyToRight, _) => l.folderSyncCopyToRight,
            (SyncAction.copyToLeft, _) => l.folderSyncCopyToLeft,
            (SyncAction.delete, _) => l.delete,
            (_, SyncDiffKind.conflict) => l.folderSyncTagConflict,
            (_, SyncDiffKind.typeConflict) => l.folderSyncTagTypeConflict,
            (_, SyncDiffKind.caseConflict) => l.folderSyncTagCaseConflict,
            _ => l.folderSyncSkip,
          };
    return Tooltip(
      message: tip,
      waitDuration: const Duration(milliseconds: 400),
      child: InkWell(
        key: ValueKey('sync-action-${item.relPath}'),
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: _busy || !(item.canCopyToLeft || item.canCopyToRight) ? null : () => _cycle(item),
        child: SizedBox(
          width: 32,
          height: 22,
          child: Center(
            child: failure != null
                ? Icon(AppIcons.error_outline_rounded, size: 16, color: scheme.error)
                : skipped && item.isConflict
                ? Text(
                    '≠',
                    style: TextStyle(fontSize: 16, height: 1, fontWeight: FontWeight.w700, color: ink),
                  )
                : Icon(
                    switch (item.action) {
                      SyncAction.copyToRight => AppIcons.arrow_forward,
                      SyncAction.copyToLeft => AppIcons.arrow_back,
                      SyncAction.delete => AppIcons.close,
                      SyncAction.skip => AppIcons.remove,
                    },
                    size: 16,
                    color: skipped ? scheme.onSurfaceVariant : ink,
                  ),
          ),
        ),
      ),
    );
  }

  Widget _favoritesList(List<FolderSyncProfile> favorites) {
    final theme = Theme.of(context);
    String side(SyncEndpoint e) {
      final path = PrivacyScope.mask(context, e.path, maskAll: e.isLocal);
      if (e.isLocal) return path;
      return '${PrivacyScope.mask(context, _resolveHost(e.hostId, null)?.title ?? e.label)}:$path';
    }

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(Space.md),
          children: [
            for (final profile in favorites)
              ListRowSurface.tile(
                ListTile(
                  dense: true,
                  leading: Icon(AppIcons.bookmark, size: 18, color: theme.colorScheme.primary),
                  title: PrivacyText(profile.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${side(profile.left)}  ↔  ${side(profile.right)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => _loadFavorite(profile),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar(AppLocalizations l) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final plan = _comparison?.plan;
    final conflicts = plan?.items.where((i) => i.kind == SyncDiffKind.conflict).length ?? 0;
    return SizedBox(
      height: _barHeight,
      child: Stack(
        children: [
          if (_running)
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: ValueListenableBuilder(
                valueListenable: _runProgress,
                builder: (_, p, _) => LinearProgressIndicator(
                  minHeight: 2,
                  value: p == null
                      ? null
                      : p.totalBytes > 0
                      ? (p.completedBytes / p.totalBytes).clamp(0, 1)
                      : p.completedItems / p.totalItems.clamp(1, 1 << 31),
                ),
              ),
            )
          else if (_scanning)
            const Positioned(left: 0, right: 0, top: 0, child: LinearProgressIndicator(minHeight: 2)),
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.md),
              child: Row(
                children: [
                  Expanded(child: _status(l, plan)),
                  const SizedBox(width: Space.sm),
                  if (_busy)
                    TextButton(key: const ValueKey('sync-cancel-op'), onPressed: _stop, child: Text(l.cancel))
                  else ...[
                    if (conflicts > 0) ...[
                      AppMenuButton<SyncAction>(
                        key: const ValueKey('sync-conflicts'),
                        onSelected: (action) => setState(
                          () => _comparison = _comparison!.withPlan(_comparison!.plan.resolveConflicts(action)),
                        ),
                        items: () => [
                          AppMenuItem(
                            value: SyncAction.copyToRight,
                            label: l.folderSyncResolveLeft,
                            icon: AppIcons.arrow_forward,
                          ),
                          AppMenuItem(
                            value: SyncAction.copyToLeft,
                            label: l.folderSyncResolveRight,
                            icon: AppIcons.arrow_back,
                          ),
                          AppMenuItem(value: SyncAction.skip, label: l.folderSyncResolveSkip, icon: AppIcons.block),
                        ],
                        child: _DropLabel(
                          l.folderSyncFilterConflicts(conflicts),
                          tint: readableColor(BrandPalette.of(context).warning, scheme.surface, 4.5),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                    ],
                    FilledButton(
                      key: const ValueKey('sync-start'),
                      onPressed: (plan?.actionCount ?? 0) == 0 ? null : () => unawaited(_syncNow()),
                      child: Text(l.folderSyncStart),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _status(AppLocalizations l, SyncPlan? plan) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    Widget line(String text, [Color? color]) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: color == null ? muted : muted?.copyWith(color: color),
    );
    if (_running) {
      return ValueListenableBuilder(
        valueListenable: _runProgress,
        builder: (_, p, _) => p == null
            ? const SizedBox.shrink()
            : line(
                [
                  l.folderSyncRunning(p.completedItems, p.totalItems, formatFileSize(p.completedBytes)),
                  if (p.currentPath.isNotEmpty) p.currentPath,
                ].join('  '),
              ),
      );
    }
    if (_result case final result?) {
      if (result.cancelled) return line(l.folderSyncCancelled(result.succeeded));
      if (result.hasFailures) {
        return line(l.folderSyncDonePartial(result.succeeded, result.failures.length), theme.colorScheme.error);
      }
      return line(
        l.folderSyncDone(result.succeeded, formatFileSize(result.bytesTransferred)),
        readableColor(BrandPalette.of(context).success, theme.colorScheme.surface, 4.5),
      );
    }
    if (_scanning) {
      return ValueListenableBuilder(
        valueListenable: _scanProgress,
        builder: (_, p, _) => line(l.folderSyncScanning(p.leftEntries, p.rightEntries)),
      );
    }
    if (plan == null) return const SizedBox.shrink();
    if (_error case final error?) return line(_errorText(l, error), theme.colorScheme.error);
    return Text.rich(
      TextSpan(
        children: [
          if (plan.copyCount > 0)
            TextSpan(text: '${l.folderSyncSummary(plan.copyCount, formatFileSize(plan.totalBytes))} · '),
          if (plan.deleteCount > 0) ...[
            TextSpan(
              text: l.folderSyncDeletes(plan.deleteCount),
              style: TextStyle(color: readableColor(BrandPalette.of(context).danger, theme.colorScheme.surface, 4.5)),
            ),
            const TextSpan(text: ' · '),
          ],
          TextSpan(
            text: [
              l.folderSyncStats(plan.unchangedFiles, plan.excludedCount),
              if (plan.skippedLinks > 0) l.folderSyncSkippedLinks(plan.skippedLinks),
            ].join(' · '),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: muted,
    );
  }
}

/// Two mirrored halves around the action column: names outside, dates next to each other.
class _SplitRow extends StatelessWidget {
  const _SplitRow({
    required this.columns,
    this.leftName,
    this.leftSize,
    this.leftModified,
    this.middle,
    this.rightName,
    this.rightSize,
    this.rightModified,
  });

  final ({bool size, bool modified}) columns;
  final Widget? leftName, leftSize, leftModified, middle, rightName, rightSize, rightModified;

  @override
  Widget build(BuildContext context) {
    Widget size(Widget? child) => SizedBox(
      width: WorkspaceSize.fileSize,
      child: Align(alignment: Alignment.centerRight, child: child),
    );
    Widget modified(Widget? child) => SizedBox(
      width: WorkspaceSize.fileModified,
      child: Align(alignment: Alignment.centerLeft, child: child),
    );
    Widget name(Widget? child) => Expanded(
      child: Align(alignment: Alignment.centerLeft, child: child),
    );
    const gap = SizedBox(width: Space.md);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                name(leftName),
                if (columns.size) size(leftSize),
                if (columns.modified) ...[gap, modified(leftModified)],
              ],
            ),
          ),
          SizedBox(
            width: _middle,
            child: Center(child: middle),
          ),
          Expanded(
            child: Row(
              children: [
                if (columns.modified) modified(rightModified),
                if (columns.size) size(rightSize),
                if (columns.modified || columns.size) gap,
                name(rightName),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The face of a drop-down: an optional icon, its current value and a chevron.
class _DropLabel extends StatelessWidget {
  const _DropLabel(this.label, {this.icon, this.tint, this.strong = false});

  final String label;
  final IconData? icon;
  final Color? tint;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = tint ?? theme.colorScheme.onSurfaceVariant;
    return SizedBox(
      height: 28,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[Icon(icon, size: 15, color: color), const SizedBox(width: 6)],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: strong ? theme.colorScheme.onSurface : color,
                  fontWeight: strong ? FontWeight.w600 : null,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(AppIcons.expand_more, size: 14, color: color),
          ],
        ),
      ),
    );
  }
}

/// A path that turns into a text field when clicked; Enter or leaving the field applies it, Esc puts it back.
class _PathField extends StatefulWidget {
  const _PathField({
    super.key,
    required this.path,
    required this.hint,
    required this.mask,
    required this.enabled,
    required this.onSubmitted,
  });

  final String path, hint;
  final bool mask, enabled;
  final ValueChanged<String> onSubmitted;

  @override
  State<_PathField> createState() => _PathFieldState();
}

class _PathFieldState extends State<_PathField> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  var _editing = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _finish();
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _edit() {
    _text.value = TextEditingValue(
      text: widget.path,
      selection: TextSelection(baseOffset: 0, extentOffset: widget.path.length),
    );
    setState(() => _editing = true);
    _focus.requestFocus();
  }

  void _finish({bool apply = true}) {
    if (!_editing || !mounted) return;
    setState(() => _editing = false);
    final typed = _text.text.trim();
    if (apply && widget.enabled && typed.isNotEmpty && typed != widget.path) widget.onSubmitted(typed);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = mono(context, theme.textTheme.bodySmall);
    const padding = EdgeInsets.symmetric(horizontal: Space.sm);
    if (_editing) {
      return CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => _finish(apply: false)},
        child: Padding(
          padding: padding,
          child: TextField(
            controller: _text,
            focusNode: _focus,
            style: style,
            decoration: const InputDecoration.collapsed(hintText: ''),
            onSubmitted: (_) => _finish(),
          ),
        ),
      );
    }
    final empty = widget.path.isEmpty;
    return InkWell(
      onTap: widget.enabled ? _edit : null,
      child: Padding(
        padding: padding,
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            empty ? widget.hint : PrivacyScope.mask(context, widget.path, maskAll: widget.mask),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: empty ? theme.textTheme.bodySmall?.copyWith(color: BrandPalette.of(context).textMuted) : style,
          ),
        ),
      ),
    );
  }
}

/// The folders of one machine as a tree; pops with the chosen path.
class _FolderPicker extends ConsumerStatefulWidget {
  const _FolderPicker({required this.host, required this.path, required this.prompts});

  final Host? host;
  final String path;
  final ConnectPrompts prompts;

  @override
  ConsumerState<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends ConsumerState<_FolderPicker> {
  late final _browser = FileBrowser(ref.read(connectionManagerProvider));

  @override
  void initState() {
    super.initState();
    unawaited(_browser.open(widget.host, widget.prompts, at: widget.path.isEmpty ? null : widget.path));
  }

  @override
  void dispose() {
    _browser.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return PopupSurface(
      child: SizedBox(
        height: 360,
        child: ListenableBuilder(
          listenable: _browser,
          builder: (context, _) => Column(
            children: [
              Expanded(
                child: switch (_browser.status) {
                  BrowserStatus.ready => DirectoryTree(browser: _browser),
                  BrowserStatus.failed || BrowserStatus.lost => Center(child: Text(l.errConnect(''))),
                  _ => const Center(
                    child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                },
              ),
              Divider(height: 1, color: theme.colorScheme.outlineVariant),
              Padding(
                padding: const EdgeInsets.all(Space.sm),
                child: Row(
                  children: [
                    const SizedBox(width: Space.xs),
                    Expanded(
                      child: Text(
                        PrivacyScope.mask(context, _browser.path, maskAll: _browser.local),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono(context, theme.textTheme.bodySmall),
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    FilledButton(
                      key: const ValueKey('sync-folder-choose'),
                      onPressed: _browser.ready && !_browser.loading && _browser.path.isNotEmpty
                          ? () => Navigator.pop(context, _browser.path)
                          : null,
                      child: Text(l.confirm),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Folder rules above, file rules below; changes apply when the popup closes.
class _ExclusionsEditor extends StatefulWidget {
  const _ExclusionsEditor({required this.initial, required this.onChanged});

  final SyncExclusions initial;
  final ValueChanged<SyncExclusions> onChanged;

  @override
  State<_ExclusionsEditor> createState() => _ExclusionsEditorState();
}

class _ExclusionsEditorState extends State<_ExclusionsEditor> {
  final _folder = TextEditingController(), _type = TextEditingController();
  late var _rules = widget.initial;

  @override
  void dispose() {
    _folder.dispose();
    _type.dispose();
    super.dispose();
  }

  void _set(SyncExclusions next) {
    setState(() => _rules = next);
    widget.onChanged(next);
  }

  void _add(TextEditingController input, SyncExclusions Function(List<String> parts) add) {
    final parts = SyncExclusions.splitInput(input.text);
    if (parts.isEmpty) return;
    input.clear();
    _set(add(parts));
  }

  Widget _group(IconData icon, List<Widget> chips, Widget field) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SizedBox(height: 30, child: Icon(icon, size: 16, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      const SizedBox(width: Space.md),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(spacing: 6, runSpacing: 6, children: chips),
            const SizedBox(height: Space.sm),
            field,
          ],
        ),
      ),
    ],
  );

  Widget _field(String key, TextEditingController input, String hint, VoidCallback add) => TextField(
    key: ValueKey('sync-$key-input'),
    controller: input,
    style: Theme.of(context).textTheme.bodySmall,
    decoration: InputDecoration(
      isDense: true,
      hintText: hint,
      suffixIcon: IconButton(
        key: ValueKey('sync-$key-add'),
        tooltip: AppLocalizations.of(context).folderSyncAddRule,
        icon: Icon(AppIcons.add, size: 16),
        onPressed: add,
      ),
    ),
    onSubmitted: (_) => add(),
  );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final types = [
      ...commonExcludedFileTypes,
      for (final type in _rules.fileTypes)
        if (!commonExcludedFileTypes.contains(type)) type,
    ];
    void addFolders() => _add(_folder, _rules.addCustomFolders);
    void addTypes() => _add(_type, _rules.addFileTypes);
    return PopupSurface(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _group(AppIcons.folder_outlined, [
              for (final folder in builtinExcludedFolders)
                AppToggleChip(
                  key: ValueKey('sync-builtin-$folder'),
                  label: folder,
                  value: _rules.builtinFolders.contains(folder),
                  onChanged: (_) => _set(_rules.toggleBuiltin(folder)),
                ),
              for (final folder in _rules.customFolders)
                AppToggleChip(
                  key: ValueKey('sync-custom-folder-$folder'),
                  label: folder,
                  value: true,
                  onChanged: (_) => _set(_rules.removeCustomFolder(folder)),
                ),
            ], _field('custom-folder', _folder, l.folderSyncCustomFoldersHint, addFolders)),
            const SizedBox(height: Space.lg),
            _group(AppIcons.insert_drive_file_outlined, [
              for (final type in types)
                AppToggleChip(
                  key: ValueKey('sync-type-$type'),
                  label: type,
                  value: _rules.fileTypes.contains(type),
                  onChanged: (on) => _set(on ? _rules.addFileTypes([type]) : _rules.removeFileType(type)),
                ),
            ], _field('file-type', _type, l.folderSyncFileTypesHint, addTypes)),
          ],
        ),
      ),
    );
  }
}

class _HostMissingError implements Exception {
  const _HostMissingError();
}
