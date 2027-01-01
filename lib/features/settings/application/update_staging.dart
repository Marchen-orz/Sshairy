import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/app_info.dart';
import '../../../platform/desktop_window.dart';
import '../adapters/update_extract.dart';
import 'update_download.dart';
import 'update_store.dart';
import 'updates.dart';

/// Where the unpacked update of [version] currently is in its life.
class UpdateStageState {
  const UpdateStageState.idle() : version = null, download = const UpdateDownloadState.idle();

  const UpdateStageState(this.version, this.download);

  final String? version;
  final UpdateDownloadState download;

  bool get working =>
      download.status == UpdateDownloadStatus.downloading ||
      download.status == UpdateDownloadStatus.verifying ||
      download.status == UpdateDownloadStatus.extracting;

  bool readyFor(String other) => version == other && download.status == UpdateDownloadStatus.ready;
}

/// Downloads, verifies and unpacks the release zip next to the running app, then applies it when the app exits
/// (docs/DESKTOP_PLATFORMS.md "软件内更新与托盘"). The state outlives the update dialog.
class UpdateStaging extends Notifier<UpdateStageState> {
  UpdateDownloader? _downloader;
  UpdateRecord? _record;

  @override
  UpdateStageState build() {
    ref.onDispose(() {
      _downloader?.cancel();
      final window = DesktopWindow.instance;
      if (identical(window.beforeExit, _beforeExit)) window.beforeExit = null;
    });
    return const UpdateStageState.idle();
  }

  UpdateStore get _store => ref.read(updateStoreProvider);

  /// Takes up an update staged by an earlier run, once its files are still exactly what was verified.
  Future<void> restore() async {
    if (state.working || state.download.status == UpdateDownloadStatus.ready) return;
    final record = await _store.read();
    if (record == null || !record.staged || !updateIsNewer(record.version)) return;
    if (await _store.applyFailed(record.version)) {
      await _store.discard(record);
      return;
    }
    final valid = await _store.valid(record.version);
    if (!ref.mounted || valid == null || state.working || state.download.status == UpdateDownloadStatus.ready) return;
    _ready(valid);
  }

  void _ready(UpdateRecord record) {
    _record = record;
    state = UpdateStageState(
      record.version,
      UpdateDownloadState(UpdateDownloadStatus.ready, path: record.path, received: record.size, total: record.size),
    );
    DesktopWindow.instance.beforeExit = _beforeExit;
  }

  void cancel() {
    _downloader?.cancel();
  }

  Future<void> stage(ReleaseNote release, ReleaseAsset zip) async {
    if (state.working || state.readyFor(release.version)) return;
    final store = _store;
    final version = release.version;
    final existing = await store.valid(version);
    if (!ref.mounted || state.working || state.readyFor(version)) return;
    if (existing != null && existing.staged) {
      _ready(existing);
      return;
    }
    state = UpdateStageState(version, const UpdateDownloadState(UpdateDownloadStatus.downloading));
    final downloader = _downloader = ref.read(updateDownloaderProvider)();
    Directory? download;
    Directory? target;
    try {
      final root = await store.root();
      await root.create(recursive: true);
      target = Directory('${root.path}${Platform.pathSeparator}${_safeVersion(version)}');
      if (await target.exists()) await target.delete(recursive: true);
      download = await root.createTemp('download-');
      final ready = await downloader.download(
        release,
        asset: zip,
        destination: download,
        onProgress: (progress) {
          if (!ref.mounted || progress.status == UpdateDownloadStatus.ready) return;
          state = UpdateStageState(version, progress);
        },
      );
      final path = ready.path, sha256 = ready.sha256;
      if (path == null || sha256 == null) throw const UpdateDownloadFailure();
      state = UpdateStageState(version, UpdateDownloadState(UpdateDownloadStatus.extracting, received: ready.received, total: ready.total));
      await extractUpdateZip(path, target.path);
      if (!await File('${target.path}${Platform.pathSeparator}sshairy.exe').exists()) {
        throw const UpdateExtractFailure('layout');
      }
      await File('${target.path}${Platform.pathSeparator}$stagedMarkerName').writeAsString(version, flush: true);
      final record = UpdateRecord(version: version, path: target.path, size: ready.received, sha256: sha256, staged: true);
      await store.write(record);
      if (ref.mounted) _ready(record);
    } on UpdateDownloadCancelled {
      await _remove(target);
      if (ref.mounted) state = const UpdateStageState.idle();
    } on Object catch (error) {
      await _remove(target);
      if (ref.mounted) state = UpdateStageState(version, UpdateDownloadState.failed(error));
    } finally {
      await _remove(download);
      if (identical(_downloader, downloader)) _downloader = null;
    }
  }

  Future<void> _remove(Directory? directory) async {
    if (directory == null) return;
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Leftovers are swept at the next start.
    }
  }

  /// Closes through the confirmed quit path and starts the new version once the files are in place.
  Future<void> restartToUpdate() => DesktopWindow.instance.restart();

  /// Runs while the app is exiting, after everything is saved: true when it has taken over starting the new version.
  Future<bool> _beforeExit(bool relaunch) async {
    final record = _record;
    if (record == null || !record.staged) return false;
    try {
      final applied = Platform.isWindows && await _apply(record, relaunch: relaunch);
      if (applied) _record = null;
      return applied && relaunch;
    } on Object {
      return false;
    }
  }

  Future<bool> _apply(UpdateRecord record, {required bool relaunch}) async {
    final staged = record.path;
    final executable = File(Platform.resolvedExecutable);
    final portable = Platform.environment['SSHAIRY_PORTABLE_ROOT']?.trim() ?? '';
    if (portable.isNotEmpty) return _applyPortable(record, relaunch: relaunch);
    // The staged copy of the new exe is the helper: it does not hold a lock on the install directory it replaces.
    final helper = '$staged${Platform.pathSeparator}sshairy.exe';
    final process = await Process.start(
      helper,
      ['--apply-update', '$pid', staged, executable.parent.path, relaunch ? '1' : '0'],
      workingDirectory: staged,
      mode: ProcessStartMode.detached,
    );
    if (relaunch) await DesktopWindow.instance.allowForeground(process.pid);
    return true;
  }

  /// The portable launcher prefers a newer unpacked copy named in `latest.txt` over the one it carries.
  Future<bool> _applyPortable(UpdateRecord record, {required bool relaunch}) async {
    final local = Platform.environment['LOCALAPPDATA'];
    if (local == null || local.isEmpty) return false;
    final cache = '$local\\sshairy\\portable';
    final arch =
        (Platform.environment['PROCESSOR_ARCHITECTURE']?.toLowerCase() == 'arm64' ||
            Platform.environment['PROCESSOR_ARCHITEW6432']?.toLowerCase() == 'arm64')
        ? 'arm64'
        : 'x64';
    final target = Directory('$cache\\${_safeVersion(record.version)}-$arch-update');
    await Directory(cache).create(recursive: true);
    if (await target.exists()) await target.delete(recursive: true);
    await Directory(record.path).rename(target.path);
    final executable = '${target.path}\\sshairy.exe';
    final pointer = File('$cache\\latest.txt');
    final temp = File('${pointer.path}.tmp');
    await temp.writeAsString('${record.version}\n$executable\n', flush: true);
    await temp.rename(pointer.path);
    await _store.clear();
    await _prunePortableUpdates(Directory(cache), keep: target.path);
    if (relaunch) {
      final process = await Process.start(
        executable,
        const ['--relaunch'],
        workingDirectory: target.path,
        mode: ProcessStartMode.detached,
      );
      await DesktopWindow.instance.allowForeground(process.pid);
    }
    return true;
  }

  Future<void> _prunePortableUpdates(Directory cache, {required String keep}) async {
    final currentDir = File(Platform.resolvedExecutable).parent.path.toLowerCase();
    final keepPath = keep.toLowerCase();
    try {
      await for (final entry in cache.list(followLinks: false)) {
        if (entry is! Directory) continue;
        final lower = entry.path.toLowerCase();
        if (!lower.endsWith('-update') || lower == keepPath || lower == currentDir) continue;
        try {
          await entry.delete(recursive: true);
        } on FileSystemException {
          // A locked older copy will be swept on the next update.
        }
      }
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }
}

String _safeVersion(String version) => version.replaceAll(RegExp(r'[^0-9A-Za-z.+-]'), '_');

/// The version [release] would install when it is newer than the running app.
bool updateIsNewer(String version) => isNewerVersion(version, appVersion);

final updateStagingProvider = NotifierProvider<UpdateStaging, UpdateStageState>(UpdateStaging.new);
