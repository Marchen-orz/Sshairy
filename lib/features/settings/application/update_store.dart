import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../adapters/file_digest.dart';

/// A verified update on this machine: a package file, or a directory unpacked from the update zip.
class UpdateRecord {
  const UpdateRecord({
    required this.version,
    required this.path,
    this.size = 0,
    this.sha256,
    this.staged = false,
  });

  static UpdateRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final version = json['version'], path = json['path'], size = json['size'], sha256 = json['sha256'];
    if (version is! String || version.isEmpty || path is! String || path.isEmpty) return null;
    return UpdateRecord(
      version: version,
      path: path,
      size: size is int && size >= 0 ? size : 0,
      sha256: sha256 is String && sha256.isNotEmpty ? sha256 : null,
      staged: json['staged'] == true,
    );
  }

  final String version, path;
  final int size;
  final String? sha256;

  /// [path] is an unpacked application directory rather than a package file.
  final bool staged;

  Map<String, Object?> toJson() => {
    'version': version,
    'path': path,
    'size': size,
    if (sha256 != null) 'sha256': sha256,
    if (staged) 'staged': true,
  };
}

/// File that closes a staged directory: written last, so a half-unpacked one is never taken for finished.
const stagedMarkerName = '.sshairy-staged';

/// Remembers the one verified update across restarts (docs/DESKTOP_PLATFORMS.md "软件内更新与托盘").
class UpdateStore {
  UpdateStore(this._root);

  final Future<Directory> Function() _root;

  Future<Directory> root() => _root();

  Future<File> _file() async => File('${(await _root()).path}${Platform.pathSeparator}record.json');

  Future<UpdateRecord?> read() async {
    try {
      return UpdateRecord.fromJson(jsonDecode(await (await _file()).readAsString()));
    } on Object {
      return null;
    }
  }

  Future<void> write(UpdateRecord record) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(record.toJson()), flush: true);
    await temp.rename(file.path);
  }

  Future<void> clear() async {
    try {
      await (await _file()).delete();
    } on FileSystemException {
      // Nothing was recorded.
    }
  }

  /// The record for [version] when what it points at is still exactly what was verified; anything else is dropped.
  Future<UpdateRecord?> valid(String version) async {
    final record = await read();
    if (record == null || record.version != version) return null;
    if (await _intact(record)) return record;
    await discard(record);
    return null;
  }

  Future<bool> _intact(UpdateRecord record) async {
    try {
      if (record.staged) {
        final marker = File('${record.path}${Platform.pathSeparator}$stagedMarkerName');
        final exe = File('${record.path}${Platform.pathSeparator}sshairy.exe');
        return await exe.exists() && (await marker.readAsString()).trim() == record.version;
      }
      final file = File(record.path);
      if (await file.length() != record.size) return false;
      final expected = record.sha256;
      return expected != null && await fileSha256(file) == expected;
    } on Object {
      return false;
    }
  }

  /// Forgets [record] and removes a staged directory; a downloaded package stays where the user can see it.
  Future<void> discard(UpdateRecord record) async {
    if (record.staged) {
      try {
        await Directory(record.path).delete(recursive: true);
      } on FileSystemException {
        // A locked leftover is retried at the next start.
      }
    }
    await clear();
  }

  /// The applier writes this beside the staged directories when it could not replace the installed files.
  Future<File> _failedFile() async => File('${(await _root()).path}${Platform.pathSeparator}apply-failed.txt');

  /// An earlier attempt to apply [version] failed, so the package has to be installed the old way.
  Future<bool> applyFailed(String version) async {
    try {
      return (await (await _failedFile()).readAsString()).trim() == version;
    } on Object {
      return false;
    }
  }

  /// Drops a record that no longer names a newer version than the running app, and unpacked directories nobody
  /// refers to any more.
  Future<void> prune(bool Function(String version) isNewer) async {
    final record = await read();
    if (record != null && !isNewer(record.version)) await discard(record);
    final root = await _root();
    if (!await root.exists()) return;
    final failed = await _failedFile();
    try {
      if (await failed.exists() && !isNewer((await failed.readAsString()).trim())) await failed.delete();
    } on FileSystemException {
      // Retried at the next start.
    }
    final keep = (await read())?.path;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is Directory && entry.path != keep) {
        try {
          await entry.delete(recursive: true);
        } on FileSystemException {
          // Retried at the next start.
        }
      }
    }
  }
}

/// Windows keeps updates beside the portable cache, outside the data folder; the others use the support folder.
Future<Directory> defaultUpdatesDirectory() async {
  if (Platform.isWindows) {
    final local = Platform.environment['LOCALAPPDATA'];
    if (local != null && local.isNotEmpty) return Directory('$local\\sshairy\\updates');
  }
  final support = await getApplicationSupportDirectory();
  return Directory('${support.path}${Platform.pathSeparator}updates');
}

final updateStoreProvider = Provider<UpdateStore>((_) => UpdateStore(defaultUpdatesDirectory));
