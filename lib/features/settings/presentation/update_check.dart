import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/dialog.dart';
import '../../../design/privacy.dart';
import '../../../design/theme.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/open_external.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/desktop_window.dart';
import '../../../platform/device_form_factor.dart';
import '../../../platform/mobile_platform.dart';
import '../adapters/release_notes_view.dart';
import '../application/update_download.dart';
import '../application/update_staging.dart';
import '../application/update_store.dart';
import '../application/updates.dart';
import '../settings.dart';

const runtimeUpdateInterval = Duration(minutes: 30);

/// Checks the published releases once at start-up and, when one is newer, shows its notes.
/// While the app stays open it looks again every [interval]; later looks stay quiet.
class StartupUpdatePrompt extends ConsumerStatefulWidget {
  const StartupUpdatePrompt({
    super.key,
    required this.child,
    this.enabled = true,
    this.interval = runtimeUpdateInterval,
  });

  final Widget child;

  /// Tests and probes measure their own frames, so they keep the network and the dialog out of start-up.
  final bool enabled;

  final Duration interval;

  @override
  ConsumerState<StartupUpdatePrompt> createState() => _StartupUpdatePromptState();
}

class _StartupUpdatePromptState extends ConsumerState<StartupUpdatePrompt> {
  Timer? _timer;
  StreamSubscription<void>? _offers;
  StreamSubscription<IncomingUpdate>? _pushes;
  StreamSubscription<PeerUpdate>? _peerUpdates;
  UpdateDownloader? _receiving;
  final _prompted = <String>{};

  /// A phone's request that arrived while a phone update was already being prompted.
  final _pendingRequest = ValueNotifier<PeerUpdate?>(null);
  var _showingUpdate = false;
  var _showingPeerUpdate = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _receiving?.cancel();
    unawaited(_offers?.cancel());
    unawaited(_pushes?.cancel());
    unawaited(_peerUpdates?.cancel());
    _pendingRequest.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (!mounted || !widget.enabled) return;
    _offers = ref.read(updateOffersProvider)?.listen((_) => unawaited(_check(preferRelay: true)));
    _pushes = ref.read(updatePushesProvider)?.listen((incoming) => unawaited(_receiveUpdate(incoming)));
    _peerUpdates = ref.read(updateSuggestionsProvider)?.listen((peer) => unawaited(_promptPeerUpdate(peer)));
    if (_offers != null) {
      ref.listenManual(updateRelayProvider, (previous, next) {
        if (previous == null && next != null && ref.read(updateCheckProvider).status == UpdateStatus.failed) {
          unawaited(_check(preferRelay: true));
        }
      });
    }
    unawaited(_restoreStaged());
    await _check();
    if (!mounted || !widget.enabled) return;
    _timer = Timer.periodic(widget.interval, (_) => _recheck());
  }

  /// A verified update from an earlier run applies when the app exits, whether or not a check succeeds this time.
  Future<void> _restoreStaged() async {
    try {
      await ref.read(updateStoreProvider).prune(updateIsNewer);
      if (mounted) await ref.read(updateStagingProvider.notifier).restore();
    } on Object {
      // No update directory or an unreadable one: the update dialog starts from scratch.
    }
  }

  /// With automatic updates on, a package this build can unpack itself is fetched without a dialog.
  Future<bool> _autoStage(UpdateState state) async {
    final latest = state.latest;
    if (latest == null || state.status != UpdateStatus.available) return false;
    try {
      if (!ref.read(settingsProvider).get(SettingKeys.autoUpdate)) return false;
      final delivery = await ref.read(updateDeliveryProvider.future);
      final zip = delivery.inPlaceAssetFor(latest.assets);
      if (zip == null || await ref.read(updateStoreProvider).applyFailed(latest.version)) return false;
      if (mounted) unawaited(ref.read(updateStagingProvider.notifier).stage(latest, zip));
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _check({bool preferRelay = false}) async {
    if (!mounted || !widget.enabled || _showingUpdate) return;
    _showingUpdate = true;
    try {
      await ref.read(updateCheckProvider.notifier).check(preferRelay: preferRelay);
      if (!mounted) return;
      final state = ref.read(updateCheckProvider);
      if (state.status == UpdateStatus.available && !await _autoStage(state) && mounted) {
        await showReleaseNotes(context, state, preferRelay: preferRelay);
      }
    } finally {
      _showingUpdate = false;
    }
  }

  Future<void> _promptPeerUpdate(PeerUpdate peer) async {
    if (!mounted || !widget.enabled || peer.lifetime.isCancelled) return;
    if (_showingPeerUpdate) {
      // The open dialog starts sending when it is for this phone; otherwise the request waits for it to close.
      if (peer.requested) _pendingRequest.value = peer;
      return;
    }
    final push = ref.read(updatePushProvider);
    final key = '${peer.deviceId}@${peer.version}';
    if (push == null || (!peer.requested && _prompted.contains(key))) return;
    _showingPeerUpdate = true;
    try {
      var state = ref.read(updateCheckProvider);
      if (state.releases.isEmpty) {
        await ref.read(updateCheckProvider.notifier).check(silent: !peer.requested);
        if (!mounted || peer.lifetime.isCancelled) return;
        state = ref.read(updateCheckProvider);
      }
      final latest = latestAndroidUpdate(state.releases, peer.abis);
      if (latest == null || !isNewerVersion(latest.release.version, peer.version)) {
        if (peer.requested) {
          final l = AppLocalizations.of(context);
          final message = state.status == UpdateStatus.failed
              ? l.updateFailed
              : latest == null
              ? l.updateNoPackage
              : l.upToDate;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
        }
        return;
      }
      _prompted.add(key);
      final upToDate = await showAppDialog<bool>(
        context: context,
        builder: (_) => _PeerUpdateDialog(peer: peer, update: latest, push: push, requests: _pendingRequest),
      );
      if (mounted && upToDate == true) {
        final message = AppLocalizations.of(context).updatePhoneUpToDate;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      _showingPeerUpdate = false;
      final pending = _pendingRequest.value;
      _pendingRequest.value = null;
      if (pending != null && mounted) unawaited(_promptPeerUpdate(pending));
    }
  }

  Future<void> _receiveUpdate(IncomingUpdate incoming) async {
    if (!mounted || _receiving != null) {
      await incoming.complete(false);
      return;
    }
    final downloader = _receiving = ref.read(updateDownloaderProvider)();
    try {
      String? path;
      try {
        path = (await downloader.receive(incoming)).path;
      } on UpdateDownloadFailure {
        if (mounted) {
          final l = AppLocalizations.of(context);
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l.updateDownloadFailed)));
        }
      } on UpdateDownloadCancelled {
        // The app closed while the package was arriving.
      } finally {
        await incoming.complete(path != null && mounted);
      }
      if (!mounted || path == null) return;
      await showAppDialog<void>(
        context: context,
        builder: (_) => _ReceivedUpdateDialog(path: path!, version: incoming.package.version),
      );
    } finally {
      _receiving = null;
    }
  }

  /// Later checks only feed the title-bar reminder; the start-up dialog stays a one-time interruption.
  Future<void> _recheck() async {
    if (!mounted) return;
    await ref.read(updateCheckProvider.notifier).check(silent: true);
    if (mounted) await _autoStage(ref.read(updateCheckProvider));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// A quiet title-bar reminder that a newer release exists; it opens the same notes as a manual check.
class UpdateAvailableButton extends ConsumerWidget {
  const UpdateAvailableButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(updateCheckProvider);
    final latest = state.latest;
    if (state.status != UpdateStatus.available || latest == null) return const SizedBox.shrink();
    return IconButton(
      tooltip: AppLocalizations.of(context).updateAvailable(latest.version),
      onPressed: () => showReleaseNotes(context, state),
      icon: Badge(
        smallSize: 6,
        backgroundColor: Theme.of(context).colorScheme.primary,
        child: Icon(AppIcons.system_update_alt, size: 18),
      ),
    );
  }
}

/// Checks the project's published releases on demand; nothing is fetched until the user asks.
class UpdateCheckControl extends ConsumerWidget {
  const UpdateCheckControl({super.key, this.alignment = WrapAlignment.start, this.compact = false});

  final WrapAlignment alignment;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final state = ref.watch(updateCheckProvider);
    final status = switch (state.status) {
      UpdateStatus.idle => null,
      UpdateStatus.checking => l.checkingForUpdates,
      UpdateStatus.upToDate => l.upToDate,
      UpdateStatus.available => l.updateAvailable(state.latest!.version),
      UpdateStatus.failed => l.updateFailed,
    };
    final textButtonStyle = compact
        ? TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
            minimumSize: const Size(0, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          )
        : null;
    final filledButtonStyle = compact
        ? FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
            minimumSize: const Size(0, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          )
        : null;
    final actions = <Widget>[
      if (state.status == UpdateStatus.available)
        FilledButton(
          style: filledButtonStyle,
          onPressed: () => showReleaseNotes(context, state),
          child: Text(l.updateDownload),
        )
      else ...[
        TextButton(
          style: textButtonStyle,
          onPressed: state.status == UpdateStatus.checking
              ? null
              : () => ref.read(updateCheckProvider.notifier).check(),
          child: Text(l.checkForUpdates),
        ),
        TextButton(style: textButtonStyle, onPressed: () => _showNotes(context, ref), child: Text(l.releaseNotes)),
      ],
    ];
    if (compact) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: alignment == WrapAlignment.end ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          Wrap(
            alignment: alignment,
            spacing: Space.xs,
            runSpacing: Space.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: actions,
          ),
          if (status != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: Space.sm, right: Space.sm),
              child: Text(
                status,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: state.status == UpdateStatus.failed
                      ? theme.colorScheme.error
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      );
    }
    return Wrap(
      alignment: alignment,
      spacing: Space.sm,
      runSpacing: Space.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (status != null)
          Text(
            status,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: state.status == UpdateStatus.failed ? theme.colorScheme.error : null,
            ),
          ),
        ...actions,
      ],
    );
  }

  /// Release notes stay reachable whether or not there is an update; the first look fetches them.
  Future<void> _showNotes(BuildContext context, WidgetRef ref) async {
    var state = ref.read(updateCheckProvider);
    if (state.releases.isEmpty) {
      await ref.read(updateCheckProvider.notifier).check();
      if (!context.mounted) return;
      state = ref.read(updateCheckProvider);
    }
    if (state.releases.isEmpty) return;
    if (context.mounted) await showReleaseNotes(context, state);
  }
}

Future<void> showReleaseNotes(BuildContext context, UpdateState state, {bool preferRelay = false}) {
  final latest = state.latest;
  if (latest == null) return Future.value();
  final available = state.status == UpdateStatus.available;
  return showAppDialog<void>(
    context: context,
    builder: (context) => _ReleaseNotesDialog(
      latest: latest,
      releases: available ? state.newerReleases.toList(growable: false) : state.releases,
      available: available,
      preferRelay: preferRelay,
    ),
  );
}

final updateDeliveryProvider = FutureProvider<UpdateDelivery>(
  (_) async => UpdateDelivery.current(androidAbis: Platform.isAndroid ? await MobilePlatform.updateAbis() : const []),
);

class _ReleaseNotesDialog extends ConsumerStatefulWidget {
  const _ReleaseNotesDialog({
    required this.latest,
    required this.releases,
    required this.available,
    required this.preferRelay,
  });

  final ReleaseNote latest;
  final List<ReleaseNote> releases;
  final bool available, preferRelay;

  @override
  ConsumerState<_ReleaseNotesDialog> createState() => _ReleaseNotesDialogState();
}

class _ReleaseNotesDialogState extends ConsumerState<_ReleaseNotesDialog> {
  UpdateDownloader? _downloader;
  UpdateDownloadState _download = const UpdateDownloadState.idle();
  var _installing = false;
  MobileUpdateInstallResult? _installResult;

  var _applyFailed = false;

  @override
  void initState() {
    super.initState();
    if (widget.available) unawaited(_restoreDownload());
  }

  /// A package fetched by an earlier run or dialog counts as downloaded while its file still matches its record.
  Future<void> _restoreDownload() async {
    try {
      final store = ref.read(updateStoreProvider);
      final failed = await store.applyFailed(widget.latest.version);
      if (mounted && failed) setState(() => _applyFailed = true);
      if (mounted) await ref.read(updateStagingProvider.notifier).restore();
      final record = await store.valid(widget.latest.version);
      if (!mounted || record == null || record.staged || _download.status != UpdateDownloadStatus.idle) return;
      setState(() {
        _download = UpdateDownloadState(
          UpdateDownloadStatus.ready,
          path: record.path,
          received: record.size,
          total: record.size,
          sha256: record.sha256,
        );
      });
    } on Object {
      // Nothing remembered: the dialog offers the download.
    }
  }

  @override
  void dispose() {
    _downloader?.cancel();
    super.dispose();
  }

  Future<void> _startDownload(ReleaseAsset asset, {OpenUpdateRelay? openRelay}) async {
    if (_downloader != null) return;
    final downloader = _downloader = ref.read(updateDownloaderProvider)();
    setState(() => _download = const UpdateDownloadState(UpdateDownloadStatus.downloading));
    final store = ref.read(updateStoreProvider);
    try {
      final ready = await downloader.download(
        widget.latest,
        asset: asset,
        openRelay: openRelay,
        onProgress: (state) {
          if (state.status == UpdateDownloadStatus.ready) return;
          if (mounted && identical(_downloader, downloader)) {
            setState(() => _download = state);
          }
        },
      );
      if (ready.path != null && ready.sha256 != null) {
        try {
          await store.write(
            UpdateRecord(version: widget.latest.version, path: ready.path!, size: ready.received, sha256: ready.sha256),
          );
        } on Object {
          // A read-only update store still lets this dialog install what it just downloaded.
        }
      }
      if (mounted && identical(_downloader, downloader)) {
        setState(() => _download = ready);
      }
    } on UpdateDownloadCancelled {
      if (mounted && identical(_downloader, downloader)) {
        setState(() => _download = const UpdateDownloadState.idle());
      }
    } on Object catch (error) {
      if (mounted && identical(_downloader, downloader)) {
        setState(() => _download = UpdateDownloadState.failed(error));
      }
    } finally {
      if (identical(_downloader, downloader)) _downloader = null;
    }
  }

  /// The computer downloads the whole package, checks it and sends it; this phone only waits for the result.
  Future<void> _askComputer(Future<bool> Function() request) async {
    final l = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final navigator = Navigator.of(context);
    final asked = await request();
    messenger?.showSnackBar(SnackBar(content: Text(asked ? l.updateAskedComputer : l.updateDownloadFailed)));
    if (asked && mounted) navigator.maybePop();
  }

  void _cancelDownload() {
    _downloader?.cancel();
    setState(() => _download = const UpdateDownloadState.idle());
  }

  Future<void> _install({required bool android}) async {
    final path = _download.path;
    if (path == null || _installing) return;
    setState(() {
      _installing = true;
      _installResult = null;
    });
    try {
      if (android) {
        final result = await MobilePlatform.installUpdate(path, widget.latest.version);
        if (mounted) setState(() => _installResult = result);
      } else {
        await DesktopWindow.instance.installAndQuit(path);
      }
    } on Object {
      if (mounted) setState(() => _installResult = MobileUpdateInstallResult.failed);
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  void _openReleasePage() {
    final url = widget.latest.url;
    unawaited(isMobilePlatform ? MobilePlatform.openUrl(url) : openExternal(url));
    Navigator.maybePop(context);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final latest = widget.latest;
    final delivery = widget.available ? ref.watch(updateDeliveryProvider).value : null;
    final zip = _applyFailed ? null : delivery?.inPlaceAssetFor(latest.assets);
    final staging = ref.watch(updateStagingProvider);
    // An unpackable build follows the staging that outlives this dialog; the others download for this dialog only.
    final shown = zip != null
        ? (staging.version == latest.version ? staging.download : const UpdateDownloadState.idle())
        : _download;
    final status = shown.status;
    final asset = delivery?.assetFor(latest.assets);
    final android = delivery?.operatingSystem == 'android';
    // Unsigned IPA and HAP packages require the user's own signing.
    final browserOnly = delivery?.operatingSystem == 'ios' || delivery?.operatingSystem == 'ohos';
    final relay = android ? ref.watch(updateRequestProvider) : null;
    final downloading =
        status == UpdateDownloadStatus.downloading ||
        status == UpdateDownloadStatus.verifying ||
        status == UpdateDownloadStatus.extracting;
    final installNotice = switch (_installResult) {
      MobileUpdateInstallResult.permission => l.updateAllowInstall,
      MobileUpdateInstallResult.failed => android ? l.updateApkFailed : l.updateLaunchFailed,
      _ => null,
    };
    return AppDialog(
      width: 520,
      title: Text(widget.available ? l.updateAvailable(latest.version) : l.releaseNotes),
      content: SizedBox(
        height: 360,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (delivery != null && asset == null && zip == null && !browserOnly) ...[
              Text(l.updateNoPackage, style: theme.textTheme.bodySmall),
              const SizedBox(height: Space.md),
            ],
            Expanded(
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, release) in widget.releases.indexed) ...[
                      if (index > 0) const Divider(height: Space.xl),
                      Text('${release.version} · ${release.title}', style: theme.textTheme.titleSmall),
                      if (releaseNotesFor(release.notes, Localizations.localeOf(context).languageCode) case final notes
                          when notes.isNotEmpty) ...[
                        const SizedBox(height: Space.xs),
                        ReleaseNotesView(notes),
                      ],
                    ],
                  ],
                ),
              ),
            ),
            if (status != UpdateDownloadStatus.idle &&
                !((android || zip != null) && status == UpdateDownloadStatus.ready)) ...[
              const SizedBox(height: Space.md),
              _DownloadStatus(download: shown),
            ],
            if (installNotice != null)
              Text(installNotice, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.maybePop(context),
          child: Text(status == UpdateDownloadStatus.ready ? l.later : l.close),
        ),
        if (browserOnly)
          FilledButton(onPressed: _openReleasePage, child: Text(l.openReleasePage))
        else
          TextButton(onPressed: _openReleasePage, child: Text(l.openReleasePage)),
        if (zip != null) ...[
          if (status == UpdateDownloadStatus.ready)
            FilledButton(
              onPressed: () => ref.read(updateStagingProvider.notifier).restartToUpdate(),
              child: Text(l.installNow),
            )
          else if (downloading)
            TextButton(onPressed: ref.read(updateStagingProvider.notifier).cancel, child: Text(l.cancelDownload))
          else
            FilledButton(
              onPressed: () => unawaited(ref.read(updateStagingProvider.notifier).stage(latest, zip)),
              child: Text(status == UpdateDownloadStatus.failed ? l.retryAction : l.updateDownload),
            ),
        ] else if (asset != null) ...[
          if (status == UpdateDownloadStatus.ready)
            FilledButton(
              onPressed: _installing ? null : () => _install(android: android),
              child: Text(android ? l.updateInstallApk : l.installNow),
            )
          else if (downloading)
            TextButton(onPressed: _cancelDownload, child: Text(l.cancelDownload))
          else ...[
            if (widget.preferRelay && relay != null) ...[
              TextButton(onPressed: () => _startDownload(asset), child: Text(l.updateDownload)),
              FilledButton(onPressed: () => _askComputer(relay), child: Text(l.updateViaComputer)),
            ] else ...[
              if (relay != null) TextButton(onPressed: () => _askComputer(relay), child: Text(l.updateViaComputer)),
              FilledButton(
                onPressed: () => _startDownload(asset),
                child: Text(status == UpdateDownloadStatus.failed ? l.retryAction : l.updateDownload),
              ),
            ],
          ],
        ],
      ],
    );
  }
}

class _PeerUpdateDialog extends ConsumerStatefulWidget {
  const _PeerUpdateDialog({required this.peer, required this.update, required this.push, required this.requests});

  final PeerUpdate peer;
  final AndroidUpdate update;
  final PushPeerUpdate push;
  final ValueNotifier<PeerUpdate?> requests;

  @override
  ConsumerState<_PeerUpdateDialog> createState() => _PeerUpdateDialogState();
}

class _PeerUpdateDialogState extends ConsumerState<_PeerUpdateDialog> {
  CancellationToken? _cancel;
  UpdateDownloadState _download = const UpdateDownloadState.idle();
  bool? _sent;

  @override
  void initState() {
    super.initState();
    widget.requests.addListener(_requested);
    // A request from the phone or from the Link settings already is the user's choice to send.
    if (widget.peer.requested || _takeRequest()) {
      WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _start() : null);
    }
  }

  @override
  void dispose() {
    widget.requests.removeListener(_requested);
    _cancel?.cancel();
    super.dispose();
  }

  bool _takeRequest() {
    final request = widget.requests.value;
    if (request == null ||
        request.deviceId != widget.peer.deviceId ||
        !identical(request.lifetime, widget.peer.lifetime)) {
      return false;
    }
    widget.requests.value = null;
    return true;
  }

  void _requested() {
    if (_takeRequest()) unawaited(_start());
  }

  Future<void> _start() async {
    if (_cancel != null) return;
    final peer = ref.read(currentUpdatePeerProvider)(widget.peer.deviceId);
    if (peer == null || peer.lifetime.isCancelled) {
      setState(() => _sent = false);
      return;
    }
    final target = widget.update.release.version;
    if (peer.version == target || isNewerVersion(peer.version, target)) {
      Navigator.pop(context, true);
      return;
    }
    if (!isNewerVersion(target, peer.version) || !peer.abis.contains(widget.update.abi)) {
      setState(() => _sent = false);
      return;
    }
    final cancel = CancellationToken();
    setState(() {
      _cancel = cancel;
      _download = const UpdateDownloadState(UpdateDownloadStatus.downloading);
      _sent = null;
    });
    try {
      final sent = await ref
          .read(updateDownloaderProvider)()
          .downloadAndPush(
            peer,
            widget.update,
            push: widget.push,
            cancellation: cancel,
            onProgress: (download) {
              if (mounted && !cancel.isCancelled) setState(() => _download = download);
            },
          );
      if (mounted) setState(() => _sent = sent);
    } on Object catch (error) {
      if (mounted) setState(() => _download = UpdateDownloadState.failed(error));
    } finally {
      if (mounted) setState(() => _cancel = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final version = widget.update.release.version;
    final busy = _cancel != null;
    final errorStyle = TextStyle(color: Theme.of(context).colorScheme.error);
    return AppDialog(
      width: 420,
      title: Text(l.updatePhoneAvailable(version)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.updatePhonePrompt(widget.peer.name, widget.peer.version, version)),
          if (_download.status != UpdateDownloadStatus.idle) const SizedBox(height: Space.md),
          if (_sent case final sent?)
            Text(sent ? l.linkUpdateOffered : l.linkUpdateOfferFailed, style: sent ? null : errorStyle)
          else if (_download.status == UpdateDownloadStatus.ready) ...[
            Text(l.updateSending),
            const SizedBox(height: Space.xs),
            const LinearProgressIndicator(minHeight: 4),
          ] else
            _DownloadStatus(download: _download),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            _cancel?.cancel();
            Navigator.maybePop(context);
          },
          child: Text(
            busy
                ? l.cancel
                : _sent == true
                ? l.close
                : l.later,
          ),
        ),
        if (!busy && _sent != true)
          FilledButton(onPressed: _start, child: Text(l.updatePush)),
      ],
    );
  }
}

class _ReceivedUpdateDialog extends StatefulWidget {
  const _ReceivedUpdateDialog({required this.path, required this.version});

  final String path, version;

  @override
  State<_ReceivedUpdateDialog> createState() => _ReceivedUpdateDialogState();
}

class _ReceivedUpdateDialogState extends State<_ReceivedUpdateDialog> {
  var _installing = false;
  MobileUpdateInstallResult? _result;

  Future<void> _install() async {
    if (_installing) return;
    setState(() => _installing = true);
    final result = await MobilePlatform.installUpdate(widget.path, widget.version);
    if (!mounted) return;
    if (result == MobileUpdateInstallResult.opened) {
      await Navigator.maybePop(context);
    } else {
      setState(() {
        _result = result;
        _installing = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final notice = switch (_result) {
      MobileUpdateInstallResult.permission => l.updateAllowInstall,
      MobileUpdateInstallResult.failed => l.updateApkFailed,
      _ => null,
    };
    return AppDialog(
      title: Text(l.updateReadyToInstall(widget.version)),
      content: notice == null ? null : Text(notice),
      actions: [
        TextButton(onPressed: () => Navigator.maybePop(context), child: Text(l.later)),
        FilledButton(onPressed: _installing ? null : _install, child: Text(l.updateInstallApk)),
      ],
    );
  }
}

class _DownloadStatus extends StatelessWidget {
  const _DownloadStatus({required this.download});

  final UpdateDownloadState download;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final text = theme.textTheme.bodySmall;
    final percent = download.progress == null ? null : (download.progress! * 100).round();
    return switch (download.status) {
      UpdateDownloadStatus.downloading => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(l.updateDownloading, style: text)),
              if (percent != null) Text('$percent%', style: text),
            ],
          ),
          const SizedBox(height: Space.xs),
          LinearProgressIndicator(value: download.progress, minHeight: 4),
        ],
      ),
      UpdateDownloadStatus.verifying => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.updateVerifying, style: text),
          const SizedBox(height: Space.xs),
          const LinearProgressIndicator(minHeight: 4),
        ],
      ),
      UpdateDownloadStatus.extracting => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.updateExtracting, style: text),
          const SizedBox(height: Space.xs),
          const LinearProgressIndicator(minHeight: 4),
        ],
      ),
      UpdateDownloadStatus.ready => PrivacyRevealText(
        l.updateDownloaded(download.path ?? ''),
        style: text,
        selectable: true,
      ),
      UpdateDownloadStatus.failed => Text(
        download.mismatch ? l.updateChecksumMismatch : l.updateDownloadFailed,
        style: text?.copyWith(color: theme.colorScheme.error),
      ),
      UpdateDownloadStatus.idle => const SizedBox.shrink(),
    };
  }
}
