import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/badges.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/format.dart';
import '../../../design/menu.dart';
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
import 'file_text.dart';

enum _ItemFilter { all, toRight, toLeft, conflicts, skipped }

/// Modal dialog for two-way & one-way folder comparison, exclusion filtering, saved favorites and sync execution.
class FolderSyncDialog extends ConsumerStatefulWidget {
  const FolderSyncDialog({
    super.key,
    this.panes = const [],
    this.initialLeft,
    this.initialRight,
    this.initialLeftHost,
    this.initialRightHost,
    this.onSynced,
    this.promptsBuilder,
  });

  final List<FileBrowser> panes;
  final SyncEndpoint? initialLeft;
  final SyncEndpoint? initialRight;
  final Host? initialLeftHost;
  final Host? initialRightHost;
  final void Function(SyncEndpoint left, SyncEndpoint right)? onSynced;
  final ConnectPrompts Function(BuildContext context)? promptsBuilder;

  @override
  ConsumerState<FolderSyncDialog> createState() => _FolderSyncDialogState();
}

class _FolderSyncDialogState extends ConsumerState<FolderSyncDialog> {
  final _customFolderInput = TextEditingController();
  final _fileTypeInput = TextEditingController();

  SyncEndpoint? _left;
  SyncEndpoint? _right;
  Host? _leftHost;
  Host? _rightHost;
  String? _activeProfileId;

  SyncMode _mode = SyncMode.twoWay;
  SyncCompareBy _compare = SyncCompareBy.sizeAndMtime;
  SyncExclusions _exclusions = SyncExclusions.defaults;
  bool _showExclusions = false;
  bool _exclusionsDirty = false;
  _ItemFilter _filter = _ItemFilter.all;

  bool _scanning = false;
  bool _running = false;
  CancellationToken? _cancel;
  SyncScanProgress _scanProgress = const SyncScanProgress(leftEntries: 0, rightEntries: 0);
  SyncRunProgress? _runProgress;
  SyncComparison? _comparison;
  SyncRunResult? _result;
  Object? _error;

  List<FileBrowser> get _usablePanes => [
    for (final p in widget.panes)
      if (p.ready && p.location == null && p.path.isNotEmpty) p,
  ];

  SyncEndpoint _endpointFromPane(FileBrowser browser) =>
      SyncEndpoint(hostId: browser.host?.id, path: browser.path, label: browser.host?.title ?? '');

  @override
  void initState() {
    super.initState();
    final usable = _usablePanes;
    if (widget.initialLeft != null && widget.initialRight != null) {
      _left = widget.initialLeft;
      _right = widget.initialRight;
      _leftHost = widget.initialLeftHost;
      _rightHost = widget.initialRightHost;
    } else if (usable.length >= 2) {
      _left = _endpointFromPane(usable[0]);
      _right = _endpointFromPane(usable[1]);
      _leftHost = usable[0].host;
      _rightHost = usable[1].host;
    }
    if (_left != null && _right != null) {
      _adoptMatchingFavorite();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_compareNow());
      });
    }
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _customFolderInput.dispose();
    _fileTypeInput.dispose();
    super.dispose();
  }

  void _adoptMatchingFavorite() {
    final left = _left, right = _right;
    if (left == null || right == null) return;
    final matched = ref.read(folderSyncsProvider.notifier).findForEndpoints(left, right);
    if (matched == null) {
      _activeProfileId = null;
      return;
    }
    final swapped = !matched.matchesExactOrder(left, right);
    _activeProfileId = matched.id;
    _mode = !swapped
        ? matched.mode
        : switch (matched.mode) {
            SyncMode.leftToRight => SyncMode.rightToLeft,
            SyncMode.rightToLeft => SyncMode.leftToRight,
            SyncMode.twoWay => SyncMode.twoWay,
          };
    _compare = matched.compare;
    _exclusions = matched.exclusions;
  }

  FolderSyncProfile? get _activeProfile {
    final id = _activeProfileId;
    if (id == null) return null;
    return ref.read(folderSyncsProvider).where((p) => p.id == id).firstOrNull;
  }

  bool _profileDirty(FolderSyncProfile? profile) {
    if (profile == null || _left == null || _right == null) return false;
    final exact = profile.matchesExactOrder(_left!, _right!);
    final expectedMode = exact
        ? profile.mode
        : switch (profile.mode) {
            SyncMode.leftToRight => SyncMode.rightToLeft,
            SyncMode.rightToLeft => SyncMode.leftToRight,
            SyncMode.twoWay => SyncMode.twoWay,
          };
    return _mode != expectedMode || _compare != profile.compare || _exclusions != profile.exclusions;
  }

  Host? _resolveHost(HostId? id, Host? cached) {
    if (id == null) return null;
    if (cached != null && cached.id == id) return cached;
    return ref.read(hostsProvider.notifier).byId(id);
  }

  String _endpointName(BuildContext context, AppLocalizations l, SyncEndpoint endpoint, Host? liveHost) {
    if (endpoint.isLocal) return l.thisComputer;
    final raw = liveHost?.title ?? (endpoint.label.isNotEmpty ? endpoint.label : endpoint.hostId!.value);
    return PrivacyScope.mask(context, raw);
  }

  String _defaultFavoriteName(AppLocalizations l) {
    final left = _left, right = _right;
    if (left == null || right == null) return l.folderSync;
    String leaf(SyncEndpoint e) {
      final style = e.isLocal && e.path.contains(r'\') ? PathStyle.windows : PathStyle.posix;
      final name = style.name(e.path);
      return name.isEmpty ? e.path : name;
    }

    final leftHost = _resolveHost(left.hostId, _leftHost);
    final rightHost = _resolveHost(right.hostId, _rightHost);
    final leftPrefix = left.isLocal ? '' : '${leftHost?.title ?? left.label}:';
    final rightPrefix = right.isLocal ? '' : '${rightHost?.title ?? right.label}:';
    return '$leftPrefix${leaf(left)} ↔ $rightPrefix${leaf(right)}';
  }

  ConnectPrompts _prompts(BuildContext context) => widget.promptsBuilder?.call(context) ?? DialogPrompts(context);

  Future<void> _compareNow() async {
    final left = _left, right = _right;
    if (left == null || right == null || _running) return;
    _cancel?.cancel();
    final token = CancellationToken();
    final leftHost = _resolveHost(left.hostId, _leftHost);
    final rightHost = _resolveHost(right.hostId, _rightHost);
    if ((left.hostId != null && leftHost == null) || (right.hostId != null && rightHost == null)) {
      setState(() {
        _scanning = false;
        _comparison = null;
        _result = null;
        _error = const _HostMissingError();
      });
      return;
    }
    setState(() {
      _cancel = token;
      _scanning = true;
      _exclusionsDirty = false;
      _error = null;
      _result = null;
      _scanProgress = const SyncScanProgress(leftEntries: 0, rightEntries: 0);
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
            prompts: _prompts(context),
            cancel: token,
            onProgress: (progress) {
              if (!mounted || token.isCancelled) return;
              setState(() => _scanProgress = progress);
            },
          );
      if (!mounted || token.isCancelled) return;
      setState(() {
        _scanning = false;
        _comparison = comparison;
        _filter = _ItemFilter.all;
      });
    } on Object catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() {
        _scanning = false;
        _comparison = null;
        _error = e;
      });
    } finally {
      if (identical(_cancel, token)) _cancel = null;
    }
  }

  Future<void> _executeNow() async {
    final left = _left, right = _right, comp = _comparison;
    if (left == null || right == null || comp == null || comp.plan.actionCount == 0 || _scanning || _running) return;
    final token = CancellationToken();
    final leftHost = _resolveHost(left.hostId, _leftHost);
    final rightHost = _resolveHost(right.hostId, _rightHost);
    setState(() {
      _cancel = token;
      _running = true;
      _error = null;
      _result = null;
      _runProgress = SyncRunProgress(
        completedItems: 0,
        totalItems: comp.plan.actionCount,
        completedBytes: 0,
        totalBytes: comp.plan.totalBytes,
        currentPath: '',
        currentAction: SyncAction.skip,
      );
    });
    try {
      final result = await ref
          .read(folderSyncServiceProvider)
          .execute(
            left: left,
            leftRoot: comp.leftRoot,
            right: right,
            rightRoot: comp.rightRoot,
            leftHost: leftHost,
            rightHost: rightHost,
            plan: comp.plan,
            prompts: _prompts(context),
            cancel: token,
            onProgress: (progress) {
              if (!mounted) return;
              setState(() => _runProgress = progress);
            },
          );
      if (!mounted) return;
      if (_activeProfileId != null && !result.cancelled && !result.hasFailures) {
        unawaited(ref.read(folderSyncsProvider.notifier).markSynced(_activeProfileId!, DateTime.now()));
      }
      widget.onSynced?.call(left, right);
      setState(() {
        _running = false;
        _runProgress = null;
        _result = result;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _runProgress = null;
        _error = e;
      });
    } finally {
      if (identical(_cancel, token)) _cancel = null;
    }
  }

  void _swapSides() {
    if (_scanning || _running || _left == null || _right == null) return;
    setState(() {
      final tmpEp = _left;
      _left = _right;
      _right = tmpEp;
      final tmpHost = _leftHost;
      _leftHost = _rightHost;
      _rightHost = tmpHost;
      _comparison = null;
      _result = null;
      _error = null;
      _adoptMatchingFavorite();
    });
    unawaited(_compareNow());
  }

  void _pickPane({required bool isLeft, required FileBrowser pane}) {
    if (_scanning || _running) return;
    final ep = _endpointFromPane(pane);
    setState(() {
      if (isLeft) {
        _left = ep;
        _leftHost = pane.host;
      } else {
        _right = ep;
        _rightHost = pane.host;
      }
      _comparison = null;
      _result = null;
      _error = null;
      _adoptMatchingFavorite();
    });
    if (_left != null && _right != null) unawaited(_compareNow());
  }

  void _loadFavorite(FolderSyncProfile profile) {
    if (_scanning || _running) return;
    setState(() {
      _activeProfileId = profile.id;
      _left = profile.left;
      _right = profile.right;
      _leftHost = _resolveHost(profile.left.hostId, null);
      _rightHost = _resolveHost(profile.right.hostId, null);
      _mode = profile.mode;
      _compare = profile.compare;
      _exclusions = profile.exclusions;
      _exclusionsDirty = false;
      _comparison = null;
      _result = null;
      _error = null;
    });
    unawaited(_compareNow());
  }

  Future<void> _saveOrUpdateFavorite() async {
    final left = _left, right = _right;
    if (left == null || right == null) return;
    final l = AppLocalizations.of(context);
    final store = ref.read(folderSyncsProvider.notifier);
    final existing = _activeProfile;
    if (existing != null) {
      if (!_profileDirty(existing)) {
        await _renameFavorite(existing);
        return;
      }
      final updated = existing.copyWith(
        left: left,
        right: right,
        mode: _mode,
        compare: _compare,
        exclusions: _exclusions,
      );
      await store.save(updated);
      if (mounted) setState(() {});
      return;
    }
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: l.folderSyncSaveFavorite,
        initial: _defaultFavoriteName(l),
        hint: l.folderSyncFavoriteName,
        validate: (v) => v.trim().isEmpty ? l.folderSyncFavoriteName : null,
      ),
    );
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
    final ok = await store.save(profile);
    if (!mounted) return;
    if (ok) {
      setState(() => _activeProfileId = profile.id);
    } else {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(l.errTooMany(FolderSyncStore.maxProfiles))));
    }
  }

  Future<void> _renameFavorite(FolderSyncProfile profile) async {
    final l = AppLocalizations.of(context);
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: l.folderSyncRenameFavorite,
        initial: profile.name,
        hint: l.folderSyncFavoriteName,
        validate: (v) => v.trim().isEmpty ? l.folderSyncFavoriteName : null,
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    await ref.read(folderSyncsProvider.notifier).save(profile.copyWith(name: name.trim()));
  }

  Future<void> _deleteFavorite(FolderSyncProfile profile) async {
    await ref.read(folderSyncsProvider.notifier).delete(profile.id);
    if (mounted && _activeProfileId == profile.id) {
      setState(() => _activeProfileId = null);
    }
  }

  void _setMode(SyncMode next) {
    if (_mode == next) return;
    setState(() {
      _mode = next;
      if (_comparison != null) {
        _comparison = _comparison!.replan(mode: _mode, compare: _compare);
        _result = null;
      }
    });
  }

  void _setCompare(SyncCompareBy next) {
    if (_compare == next) return;
    setState(() {
      _compare = next;
      if (_comparison != null) {
        _comparison = _comparison!.replan(mode: _mode, compare: _compare);
        _result = null;
      }
    });
  }

  void _updateExclusions(SyncExclusions next) {
    if (_exclusions == next) return;
    setState(() {
      _exclusions = next;
      if (_comparison != null) _exclusionsDirty = true;
    });
  }

  void _addCustomFolders() {
    final parts = SyncExclusions.splitInput(_customFolderInput.text);
    if (parts.isEmpty) return;
    _customFolderInput.clear();
    _updateExclusions(_exclusions.addCustomFolders(parts));
  }

  void _addFileTypes() {
    final parts = SyncExclusions.splitInput(_fileTypeInput.text);
    if (parts.isEmpty) return;
    _fileTypeInput.clear();
    _updateExclusions(_exclusions.addFileTypes(parts));
  }

  void _setItemAction(String relPath, SyncAction action) {
    final comp = _comparison;
    if (comp == null || _running) return;
    setState(() => _comparison = comp.withPlan(comp.plan.withItemAction(relPath, action)));
  }

  void _resolveAllConflicts(SyncAction action) {
    final comp = _comparison;
    if (comp == null || _running) return;
    setState(() => _comparison = comp.withPlan(comp.plan.resolveConflicts(action)));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final favorites = ref.watch(folderSyncsProvider);
    final activeProfile = _activeProfileId == null
        ? null
        : favorites.where((p) => p.id == _activeProfileId).firstOrNull;
    final dirtyFavorite = _profileDirty(activeProfile);
    final busy = _scanning || _running;
    final plan = _comparison?.plan;
    final exclusionCount =
        _exclusions.builtinFolders.length + _exclusions.customFolders.length + _exclusions.fileTypes.length;
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final bodyHeight = (viewportHeight - 230).clamp(320.0, 560.0);

    return PopScope(
      canPop: !busy,
      child: AppDialog(
        width: 820,
        icon: Icon(AppIcons.sync_alt, color: scheme.primary),
        title: Row(
          children: [
            Text(l.folderSync),
            const Spacer(),
            _favoritesMenu(context, l, favorites, activeProfile, busy),
            const SizedBox(width: Space.xs),
            IconButton(
              key: const ValueKey('sync-save-favorite'),
              tooltip: activeProfile == null
                  ? l.folderSyncSaveFavorite
                  : (dirtyFavorite ? l.folderSyncUpdateFavorite : l.folderSyncRenameFavorite),
              onPressed: busy || _left == null || _right == null ? null : _saveOrUpdateFavorite,
              constraints: const BoxConstraints.tightFor(width: 30, height: 30),
              style: IconButton.styleFrom(minimumSize: const Size(30, 30), padding: EdgeInsets.zero),
              icon: Icon(
                activeProfile != null ? AppIcons.bookmark : AppIcons.bookmark_border,
                size: 17,
                color: activeProfile != null ? (dirtyFavorite ? scheme.tertiary : scheme.primary) : null,
              ),
            ),
            IconButton(
              key: const ValueKey('sync-close'),
              tooltip: l.close,
              onPressed: busy ? null : () => Navigator.pop(context),
              constraints: const BoxConstraints.tightFor(width: 30, height: 30),
              style: IconButton.styleFrom(minimumSize: const Size(30, 30), padding: EdgeInsets.zero),
              icon: Icon(AppIcons.close, size: 17),
            ),
          ],
        ),
        content: SizedBox(
          height: bodyHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _endpointsBar(context, l, busy),
              const SizedBox(height: Space.sm),
              _controlsBar(context, l, exclusionCount, busy),
              if (_showExclusions) ...[const SizedBox(height: Space.sm), _exclusionsPanel(context, l, busy)],
              const SizedBox(height: Space.sm),
              Expanded(child: _body(context, l, favorites, plan)),
            ],
          ),
        ),
        leadingAction: _footerSummary(context, l, plan),
        actions: [
          if (busy)
            TextButton(key: const ValueKey('sync-cancel-op'), onPressed: () => _cancel?.cancel(), child: Text(l.cancel))
          else ...[
            TextButton(onPressed: () => Navigator.pop(context), child: Text(l.close)),
            if (_result != null)
              FilledButton.tonalIcon(
                key: const ValueKey('sync-recompare-after'),
                onPressed: _left != null && _right != null ? _compareNow : null,
                icon: Icon(AppIcons.refresh, size: 16),
                label: Text(l.folderSyncCompare),
              )
            else
              FilledButton.icon(
                key: const ValueKey('sync-start'),
                onPressed: plan != null && plan.actionCount > 0 && !_exclusionsDirty ? _executeNow : null,
                icon: Icon(AppIcons.sync_alt, size: 16),
                label: Text(l.folderSyncStart),
              ),
          ],
        ],
      ),
    );
  }

  Widget _favoritesMenu(
    BuildContext context,
    AppLocalizations l,
    List<FolderSyncProfile> favorites,
    FolderSyncProfile? active,
    bool busy,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = active != null
        ? PrivacyScope.mask(context, active.name)
        : favorites.isEmpty
        ? l.folderSyncFavorites
        : '${l.folderSyncFavorites} (${favorites.length})';
    return AppMenuButton<VoidCallback>(
      key: const ValueKey('sync-favorites-menu'),
      tooltip: l.folderSyncFavorites,
      enabled: !busy,
      onSelected: (fn) => fn(),
      items: () => [
        if (favorites.isEmpty)
          AppMenuItem(value: () {}, label: l.folderSyncFavoritesEmpty, enabled: false)
        else
          for (final profile in favorites)
            AppMenuItem(
              value: () => _loadFavorite(profile),
              label: PrivacyScope.mask(context, profile.name),
              glyph: profile.id == _activeProfileId ? Icon(AppIcons.check, size: 15, color: scheme.primary) : null,
            ),
        if (active != null) ...[
          const AppMenuDivider(),
          AppMenuItem(
            value: () => unawaited(_renameFavorite(active)),
            label: l.folderSyncRenameFavorite,
            icon: AppIcons.drive_file_rename_outline,
          ),
          AppMenuItem(
            value: () => unawaited(_deleteFavorite(active)),
            label: l.folderSyncDeleteFavorite,
            icon: AppIcons.delete_outline,
            destructive: true,
          ),
        ],
      ],
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(Radii.control),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.star_rounded, size: 14, color: active != null ? scheme.primary : scheme.onSurfaceVariant),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 180),
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.labelMedium),
            ),
            const SizedBox(width: 2),
            Icon(AppIcons.expand_more, size: 15, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  Widget _endpointsBar(BuildContext context, AppLocalizations l, bool busy) {
    final scheme = Theme.of(context).colorScheme;
    final usable = _usablePanes;
    Widget sideCard(bool isLeft, SyncEndpoint? endpoint, Host? cachedHost) {
      final liveHost = endpoint == null ? null : _resolveHost(endpoint.hostId, cachedHost);
      final title = endpoint == null
          ? (isLeft ? l.folderSyncLeftSide : l.folderSyncRightSide)
          : _endpointName(context, l, endpoint, liveHost);
      final maskedPath = endpoint == null ? '—' : PrivacyScope.mask(context, endpoint.path, maskAll: endpoint.isLocal);
      final card = Container(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(Radii.control),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
        ),
        child: Row(
          children: [
            Icon(
              endpoint == null || endpoint.isLocal ? AppIcons.computer_outlined : AppIcons.dns_outlined,
              size: 16,
              color: endpoint == null ? scheme.onSurfaceVariant : scheme.primary,
            ),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                  Tooltip(
                    message: maskedPath,
                    waitDuration: const Duration(milliseconds: 400),
                    child: Text(
                      maskedPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(
                        context,
                        Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (usable.length > 2) Icon(AppIcons.expand_more, size: 15, color: scheme.onSurfaceVariant),
          ],
        ),
      );
      if (usable.length <= 2) return Expanded(child: card);
      return Expanded(
        child: AppMenuButton<FileBrowser>(
          enabled: !busy,
          tooltip: isLeft ? l.folderSyncLeftSide : l.folderSyncRightSide,
          onSelected: (pane) => _pickPane(isLeft: isLeft, pane: pane),
          items: () => [
            for (final pane in usable)
              AppMenuItem(
                value: pane,
                label:
                    '${pane.local ? l.thisComputer : PrivacyScope.mask(context, pane.host!.title)} · ${PrivacyScope.mask(context, pane.path, maskAll: pane.local)}',
              ),
          ],
          child: card,
        ),
      );
    }

    return Row(
      children: [
        sideCard(true, _left, _leftHost),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.xs),
          child: IconButton(
            key: const ValueKey('sync-swap'),
            tooltip: l.folderSyncSwap,
            onPressed: busy || _left == null || _right == null ? null : _swapSides,
            constraints: const BoxConstraints.tightFor(width: 30, height: 30),
            style: IconButton.styleFrom(minimumSize: const Size(30, 30), padding: EdgeInsets.zero),
            icon: Icon(AppIcons.swap_horiz, size: 18),
          ),
        ),
        sideCard(false, _right, _rightHost),
      ],
    );
  }

  Widget _controlsBar(BuildContext context, AppLocalizations l, int exclusionCount, bool busy) {
    final scheme = Theme.of(context).colorScheme;
    return Wrap(
      spacing: Space.sm,
      runSpacing: Space.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        AppSegmented<SyncMode>(
          segments: {
            SyncMode.twoWay: l.folderSyncTwoWay,
            SyncMode.leftToRight: l.folderSyncLeftToRight,
            SyncMode.rightToLeft: l.folderSyncRightToLeft,
          },
          selected: _mode,
          onChanged: busy ? null : _setMode,
        ),
        AppSegmented<SyncCompareBy>(
          segments: {
            SyncCompareBy.sizeAndMtime: l.folderSyncCompareSizeTime,
            SyncCompareBy.sizeOnly: l.folderSyncCompareSizeOnly,
          },
          selected: _compare,
          onChanged: busy ? null : _setCompare,
        ),
        AppToggleChip(
          key: const ValueKey('sync-exclusions-toggle'),
          label: l.folderSyncExclusions(exclusionCount),
          icon: AppIcons.filter_list,
          value: _showExclusions,
          onChanged: busy ? null : (v) => setState(() => _showExclusions = v),
        ),
        if (_exclusionsDirty)
          FilledButton.tonalIcon(
            key: const ValueKey('sync-recompare'),
            onPressed: busy || _left == null || _right == null ? null : _compareNow,
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: Space.md),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(AppIcons.refresh, size: 15),
            label: Text(l.folderSyncCompare),
          )
        else
          OutlinedButton.icon(
            key: const ValueKey('sync-recompare'),
            onPressed: busy || _left == null || _right == null ? null : _compareNow,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: Space.md),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              side: BorderSide(color: scheme.outlineVariant),
            ),
            icon: Icon(AppIcons.refresh, size: 15),
            label: Text(l.folderSyncCompare),
          ),
      ],
    );
  }

  Widget _exclusionsPanel(BuildContext context, AppLocalizations l, bool busy) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labelStyle = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final customFileTypes = [
      for (final type in _exclusions.fileTypes)
        if (!commonExcludedFileTypes.any((c) => c.toLowerCase() == type.toLowerCase())) type,
    ];
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 270),
      child: Container(
        key: const ValueKey('sync-exclusions-panel'),
        padding: const EdgeInsets.all(Space.md),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(Radii.card),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l.folderSyncBuiltinFolders, style: labelStyle),
              const SizedBox(height: Space.xs),
              Wrap(
                spacing: Space.xs,
                runSpacing: Space.xs,
                children: [
                  for (final folder in builtinExcludedFolders)
                    AppToggleChip(
                      key: ValueKey('sync-builtin-$folder'),
                      label: folder,
                      value: _exclusions.builtinFolders.contains(folder),
                      onChanged: busy ? null : (_) => _updateExclusions(_exclusions.toggleBuiltin(folder)),
                    ),
                ],
              ),
              const SizedBox(height: Space.md),
              LayoutBuilder(
                builder: (context, constraints) {
                  final customFoldersCol = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(l.folderSyncCustomFolders, style: labelStyle),
                      const SizedBox(height: Space.xs),
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 32,
                              child: TextField(
                                key: const ValueKey('sync-custom-folder-input'),
                                controller: _customFolderInput,
                                enabled: !busy,
                                style: theme.textTheme.bodySmall,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: l.folderSyncCustomFoldersHint,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 7),
                                ),
                                onSubmitted: (_) => _addCustomFolders(),
                              ),
                            ),
                          ),
                          const SizedBox(width: Space.xs),
                          FilledButton.tonal(
                            key: const ValueKey('sync-custom-folder-add'),
                            onPressed: busy ? null : _addCustomFolders,
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 32),
                              padding: const EdgeInsets.symmetric(horizontal: Space.md),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(l.folderSyncAddRule),
                          ),
                        ],
                      ),
                      if (_exclusions.customFolders.isNotEmpty) ...[
                        const SizedBox(height: Space.xs),
                        Wrap(
                          spacing: Space.xs,
                          runSpacing: Space.xs,
                          children: [
                            for (final folder in _exclusions.customFolders)
                              _RulePill(
                                key: ValueKey('sync-custom-folder-$folder'),
                                label: folder,
                                onRemove: busy ? null : () => _updateExclusions(_exclusions.removeCustomFolder(folder)),
                              ),
                          ],
                        ),
                      ],
                    ],
                  );
                  final fileTypesCol = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(l.folderSyncFileTypes, style: labelStyle),
                      const SizedBox(height: Space.xs),
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 32,
                              child: TextField(
                                key: const ValueKey('sync-file-type-input'),
                                controller: _fileTypeInput,
                                enabled: !busy,
                                style: theme.textTheme.bodySmall,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: l.folderSyncFileTypesHint,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 7),
                                ),
                                onSubmitted: (_) => _addFileTypes(),
                              ),
                            ),
                          ),
                          const SizedBox(width: Space.xs),
                          FilledButton.tonal(
                            key: const ValueKey('sync-file-type-add'),
                            onPressed: busy ? null : _addFileTypes,
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 32),
                              padding: const EdgeInsets.symmetric(horizontal: Space.md),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(l.folderSyncAddRule),
                          ),
                        ],
                      ),
                      const SizedBox(height: Space.xs),
                      Wrap(
                        spacing: Space.xs,
                        runSpacing: Space.xs,
                        children: [
                          for (final ext in commonExcludedFileTypes)
                            AppToggleChip(
                              key: ValueKey('sync-common-ext-$ext'),
                              label: ext,
                              value: _exclusions.fileTypes.any((t) => t.toLowerCase() == ext.toLowerCase()),
                              onChanged: busy
                                  ? null
                                  : (on) => _updateExclusions(
                                      on
                                          ? _exclusions.addFileTypes([ext])
                                          : _exclusions.removeFileType(
                                              _exclusions.fileTypes.firstWhere(
                                                (t) => t.toLowerCase() == ext.toLowerCase(),
                                                orElse: () => ext,
                                              ),
                                            ),
                                    ),
                            ),
                          for (final ext in customFileTypes)
                            _RulePill(
                              key: ValueKey('sync-custom-ext-$ext'),
                              label: ext,
                              onRemove: busy ? null : () => _updateExclusions(_exclusions.removeFileType(ext)),
                            ),
                        ],
                      ),
                    ],
                  );
                  if (constraints.maxWidth < 520) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        customFoldersCol,
                        const SizedBox(height: Space.md),
                        fileTypesCol,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: customFoldersCol),
                      const SizedBox(width: Space.md),
                      Expanded(child: fileTypesCol),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, AppLocalizations l, List<FolderSyncProfile> favorites, SyncPlan? plan) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (_scanning) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
            const SizedBox(height: Space.md),
            Text(
              l.folderSyncScanning(_scanProgress.leftEntries, _scanProgress.rightEntries),
              style: theme.textTheme.bodyMedium,
            ),
            if (_scanProgress.currentPath.isNotEmpty) ...[
              const SizedBox(height: Space.xs),
              Text(
                _scanProgress.currentPath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: mono(context, theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
              ),
            ],
          ],
        ),
      );
    }

    if (_running && _runProgress != null) {
      final p = _runProgress!;
      final ratio = p.totalBytes > 0
          ? (p.completedBytes / p.totalBytes).clamp(0.0, 1.0)
          : p.totalItems > 0
          ? (p.completedItems / p.totalItems).clamp(0.0, 1.0)
          : null;
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(value: ratio, borderRadius: BorderRadius.circular(Radii.pill)),
              const SizedBox(height: Space.md),
              Text(
                l.folderSyncRunning(p.completedItems, p.totalItems, formatFileSize(p.completedBytes)),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
              if (p.currentPath.isNotEmpty) ...[
                const SizedBox(height: Space.xs),
                Text(
                  p.currentPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: mono(context, theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (_result case final result?) {
      return _resultView(context, l, result);
    }

    if (_error != null) {
      final message = _error is _HostMissingError
          ? l.folderSyncHostMissing
          : _error is ConnectError
          ? l.errConnect('')
          : fileError(l, _error);
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.error_outline_rounded, size: 28, color: scheme.error),
            const SizedBox(height: Space.sm),
            Text(message, style: theme.textTheme.bodyMedium?.copyWith(color: scheme.error)),
          ],
        ),
      );
    }

    if (_left == null || _right == null) {
      if (favorites.isEmpty) {
        return Center(
          child: Text(
            l.folderSyncNeedTwoFolders,
            style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: Space.sm),
            child: Text(
              l.folderSyncNeedTwoFolders,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: ListView.separated(
              itemCount: favorites.length,
              separatorBuilder: (_, _) => const SizedBox(height: Space.xs),
              itemBuilder: (context, index) {
                final fav = favorites[index];
                final leftHost = _resolveHost(fav.left.hostId, null);
                final rightHost = _resolveHost(fav.right.hostId, null);
                return InkWell(
                  borderRadius: BorderRadius.circular(Radii.control),
                  onTap: () => _loadFavorite(fav),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(Radii.control),
                      border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
                    ),
                    child: Row(
                      children: [
                        Icon(AppIcons.star_rounded, size: 16, color: scheme.primary),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(PrivacyScope.mask(context, fav.name), style: theme.textTheme.labelLarge),
                              Text(
                                '${_endpointName(context, l, fav.left, leftHost)}:${PrivacyScope.mask(context, fav.left.path, maskAll: fav.left.isLocal)}  ↔  ${_endpointName(context, l, fav.right, rightHost)}:${PrivacyScope.mask(context, fav.right.path, maskAll: fav.right.isLocal)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: mono(
                                  context,
                                  theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: l.folderSyncDeleteFavorite,
                          onPressed: () => unawaited(_deleteFavorite(fav)),
                          constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                          style: IconButton.styleFrom(minimumSize: const Size(28, 28), padding: EdgeInsets.zero),
                          icon: Icon(AppIcons.delete_outline, size: 16, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    if (plan == null) return const SizedBox.shrink();

    if (plan.items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.check_circle_outline, size: 30, color: scheme.primary),
            const SizedBox(height: Space.sm),
            Text(l.folderSyncUpToDate, style: theme.textTheme.titleSmall),
            const SizedBox(height: Space.xs),
            Text(_statsText(l, plan), style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          ],
        ),
      );
    }

    final visible = [
      for (final item in plan.items)
        if (switch (_filter) {
          _ItemFilter.all => true,
          _ItemFilter.toRight => item.action == SyncAction.copyToRight,
          _ItemFilter.toLeft => item.action == SyncAction.copyToLeft,
          _ItemFilter.conflicts => item.isConflict,
          _ItemFilter.skipped => item.action == SyncAction.skip,
        })
          item,
    ];
    final hasResolvableConflicts = plan.items.any((i) => i.kind == SyncDiffKind.conflict);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: Space.xs,
          runSpacing: Space.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _filterChip(l.folderSyncFilterAll(plan.items.length), _ItemFilter.all),
            if (plan.toRightCount > 0) _filterChip('→ ${plan.toRightCount}', _ItemFilter.toRight),
            if (plan.toLeftCount > 0) _filterChip('← ${plan.toLeftCount}', _ItemFilter.toLeft),
            if (plan.conflictCount > 0)
              _filterChip(l.folderSyncFilterConflicts(plan.conflictCount), _ItemFilter.conflicts),
            if (plan.skippedCount > 0) _filterChip('${l.folderSyncSkip} (${plan.skippedCount})', _ItemFilter.skipped),
            if (hasResolvableConflicts) ...[
              const SizedBox(width: Space.xs),
              AppActionChip(
                key: const ValueKey('sync-resolve-left'),
                label: l.folderSyncResolveLeft,
                onPressed: () => _resolveAllConflicts(SyncAction.copyToRight),
              ),
              AppActionChip(
                key: const ValueKey('sync-resolve-right'),
                label: l.folderSyncResolveRight,
                onPressed: () => _resolveAllConflicts(SyncAction.copyToLeft),
              ),
              AppActionChip(
                key: const ValueKey('sync-resolve-skip'),
                label: l.folderSyncResolveSkip,
                onPressed: () => _resolveAllConflicts(SyncAction.skip),
              ),
            ],
            Padding(
              padding: const EdgeInsets.only(left: Space.xs),
              child: Text(
                _statsText(l, plan),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
        const SizedBox(height: Space.sm),
        Expanded(
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(Radii.control),
              border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Radii.control),
              child: ListView.separated(
                itemCount: visible.length,
                separatorBuilder: (_, _) => Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: .4)),
                itemBuilder: (context, index) => _itemRow(context, l, visible[index]),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _filterChip(String label, _ItemFilter target) =>
      AppToggleChip(label: label, value: _filter == target, onChanged: (_) => setState(() => _filter = target));

  String _statsText(AppLocalizations l, SyncPlan plan) {
    final base = l.folderSyncStats(plan.unchangedFiles, plan.excludedCount);
    return plan.skippedLinks > 0 ? '$base · ${l.folderSyncSkippedLinks(plan.skippedLinks)}' : base;
  }

  Widget _itemRow(BuildContext context, AppLocalizations l, SyncItem item) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);

    String meta(FileEntry? e) {
      if (e == null) return '—';
      if (e.isDir) return '/';
      final size = formatSize(e.size);
      final time = e.modified == null ? '' : formatTime(e.modified).substring(5);
      return time.isEmpty ? size : '$size · $time';
    }

    final (tagLabel, tagColor) = switch (item.kind) {
      SyncDiffKind.leftOnly || SyncDiffKind.rightOnly => (l.folderSyncTagNew, scheme.primary),
      SyncDiffKind.leftNewer || SyncDiffKind.rightNewer => (l.folderSyncTagNewer, palette.controlPrimary),
      SyncDiffKind.conflict => (l.folderSyncTagConflict, const Color(0xFFD97706)),
      SyncDiffKind.typeConflict => (l.folderSyncTagTypeConflict, scheme.error),
      SyncDiffKind.caseConflict => (l.folderSyncTagCaseConflict, scheme.error),
      SyncDiffKind.unchanged => ('', scheme.onSurfaceVariant),
    };

    Widget actButton({
      required Key key,
      required IconData icon,
      required String tip,
      required bool active,
      required bool enabled,
      required Color color,
      required VoidCallback onTap,
    }) => Tooltip(
      message: tip,
      waitDuration: const Duration(milliseconds: 400),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: enabled ? onTap : null,
        child: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: active ? color.withValues(alpha: .16) : Colors.transparent,
            borderRadius: BorderRadius.circular(Radii.control),
            border: active ? Border.all(color: color.withValues(alpha: .5)) : null,
          ),
          child: Icon(
            icon,
            size: 14,
            color: !enabled
                ? scheme.onSurfaceVariant.withValues(alpha: .22)
                : active
                ? color
                : scheme.onSurfaceVariant.withValues(alpha: .7),
          ),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 6),
      child: Row(
        children: [
          Icon(
            item.isDirectory ? AppIcons.folder_outlined : AppIcons.insert_drive_file_outlined,
            size: 15,
            color: item.isDirectory ? scheme.primary : scheme.onSurfaceVariant,
          ),
          const SizedBox(width: Space.sm),
          Expanded(
            flex: 4,
            child: Tooltip(
              message: item.relPath,
              waitDuration: const Duration(milliseconds: 400),
              child: Text(
                item.isDirectory ? '${item.relPath}/' : item.relPath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: mono(context, theme.textTheme.bodySmall),
              ),
            ),
          ),
          const SizedBox(width: Space.sm),
          SizedBox(
            width: 118,
            child: Text(
              meta(item.left),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: muted,
            ),
          ),
          const SizedBox(width: Space.sm),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              actButton(
                key: ValueKey('sync-to-right-${item.relPath}'),
                icon: AppIcons.arrow_forward,
                tip: l.folderSyncCopyToRight,
                active: item.action == SyncAction.copyToRight,
                enabled: item.canCopyToRight,
                color: scheme.primary,
                onTap: () => _setItemAction(item.relPath, SyncAction.copyToRight),
              ),
              actButton(
                key: ValueKey('sync-skip-${item.relPath}'),
                icon: AppIcons.remove,
                tip: l.folderSyncSkip,
                active: item.action == SyncAction.skip,
                enabled: true,
                color: scheme.onSurfaceVariant,
                onTap: () => _setItemAction(item.relPath, SyncAction.skip),
              ),
              actButton(
                key: ValueKey('sync-to-left-${item.relPath}'),
                icon: AppIcons.arrow_back,
                tip: l.folderSyncCopyToLeft,
                active: item.action == SyncAction.copyToLeft,
                enabled: item.canCopyToLeft,
                color: scheme.tertiary,
                onTap: () => _setItemAction(item.relPath, SyncAction.copyToLeft),
              ),
            ],
          ),
          const SizedBox(width: Space.sm),
          SizedBox(
            width: 118,
            child: Text(meta(item.right), maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
          ),
          const SizedBox(width: Space.sm),
          SizedBox(
            width: 72,
            child: Align(
              alignment: Alignment.centerRight,
              child: AppTag(label: tagLabel, tone: tagColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultView(BuildContext context, AppLocalizations l, SyncRunResult result) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final headline = result.cancelled
        ? l.folderSyncCancelled(result.succeeded)
        : result.hasFailures
        ? l.folderSyncDonePartial(result.succeeded, result.failures.length)
        : l.folderSyncDone(result.succeeded, formatFileSize(result.bytesTransferred));
    final icon = result.cancelled
        ? AppIcons.warning_amber_rounded
        : result.hasFailures
        ? AppIcons.error_outline_rounded
        : AppIcons.check_circle_outline;
    final color = result.cancelled
        ? const Color(0xFFD97706)
        : result.hasFailures
        ? scheme.error
        : scheme.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(Space.md),
          decoration: BoxDecoration(
            color: toneFill(context, color, scheme.surface),
            borderRadius: BorderRadius.circular(Radii.control),
            border: Border.all(color: color.withValues(alpha: .35)),
          ),
          child: Row(
            children: [
              Icon(icon, size: 20, color: color),
              const SizedBox(width: Space.sm),
              Expanded(child: Text(headline, style: theme.textTheme.titleSmall)),
              if (result.copiedToRight > 0) AppTag(label: '→ ${result.copiedToRight}', tone: scheme.primary),
              if (result.copiedToLeft > 0) ...[
                const SizedBox(width: Space.xs),
                AppTag(label: '← ${result.copiedToLeft}', tone: scheme.tertiary),
              ],
            ],
          ),
        ),
        if (result.hasFailures) ...[
          const SizedBox(height: Space.sm),
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(Radii.control),
                border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
              ),
              child: ListView.separated(
                itemCount: result.failures.length,
                separatorBuilder: (_, _) => Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: .4)),
                itemBuilder: (context, index) {
                  final f = result.failures[index];
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            f.relPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono(context, theme.textTheme.bodySmall),
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        Text(fileErrorCode(l, f.code), style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget? _footerSummary(BuildContext context, AppLocalizations l, SyncPlan? plan) {
    if (_scanning || _running || _result != null || plan == null) return null;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          l.folderSyncSummary(plan.actionCount, formatFileSize(plan.totalBytes)),
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        if (plan.unresolvedConflicts > 0) ...[
          const SizedBox(width: Space.sm),
          AppTag(label: l.folderSyncFilterConflicts(plan.unresolvedConflicts), tone: const Color(0xFFD97706)),
        ],
      ],
    );
  }
}

class _RulePill extends StatelessWidget {
  const _RulePill({super.key, required this.label, required this.onRemove});

  final String label;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      height: 26,
      padding: const EdgeInsets.only(left: Space.sm, right: 4),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(Radii.pill),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: mono(context, theme.textTheme.labelSmall)),
          const SizedBox(width: 2),
          InkWell(
            borderRadius: BorderRadius.circular(Radii.pill),
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(AppIcons.close, size: 13, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

class _HostMissingError implements Exception {
  const _HostMissingError();
}
