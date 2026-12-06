import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../foundation/data_dir.dart';

/// Overridden in main(); elsewhere (tests) the data folder is simply its own default.
final dataLocationProvider = Provider<DataLocation>((ref) {
  final dir = ref.read(dataDirProvider);
  return DataLocation(bootstrap: dir, path: dir);
});

/// Where the app keeps its data and how it got there (docs/DATA_DIRECTORY.md). Resolved once in main().
class DataLocation {
  const DataLocation({
    required this.bootstrap,
    required this.path,
    this.system,
    this.portableRoot,
    this.overridden = false,
    this.lastError,
  });

  /// The default folder; it holds the pointer file when the data lives elsewhere.
  final String bootstrap;

  /// The data folder every store writes under.
  final String path;

  /// The platform app support folder: secrets, the single-instance lock and the port file stay here.
  final String? system;

  /// The folder of the portable launcher, when this run came from one.
  final String? portableRoot;

  /// Chosen with `--data-dir` for this run only; it cannot be changed from settings.
  final bool overridden;

  /// False when the pointer names a folder that is gone (an unplugged drive, a deleted folder). Checked live, so a
  /// retry notices a drive that came back.
  bool get available => Directory(path).existsSync();

  /// Why the last requested move did not happen; cleared by the next request.
  final DataMoveError? lastError;

  bool get portable => portableRoot != null;
  bool get isDefault => samePath(path, bootstrap);
  bool get canChange => !overridden && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  String get pointerFile => joinPath(bootstrap, pointerName);

  static const pointerName = 'data-location.json';
  static const portableFolder = 'sshairy-data';
  static const portableEnvironment = 'SSHAIRY_PORTABLE_ROOT';
}

enum DataMoveErrorCode { conflict, copyFailed, verifyFailed, unavailable }

class DataMoveError {
  const DataMoveError(this.code, [this.detail = '']);

  final DataMoveErrorCode code;
  final String detail;

  Map<String, Object?> toJson() => {'code': code.name, if (detail.isNotEmpty) 'detail': detail};

  static DataMoveError? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final code = DataMoveErrorCode.values.asNameMap()[raw['code']];
    if (code == null) return null;
    final detail = raw['detail'];
    return DataMoveError(code, detail is String ? detail : '');
  }
}

/// Files that belong to the platform folder and never move with the data.
const _systemFiles = {'instance.lock', 'instance.port', 'flutter_secure_storage.dat', DataLocation.pointerName};

bool _staysBehind(String relative) {
  final name = relative.split(RegExp(r'[\\/]')).last;
  if (name.endsWith('.lock')) return true;
  if (!relative.contains(RegExp(r'[\\/]'))) {
    if (_systemFiles.contains(name)) return true;
    // WindowsSecretFile writes through `<file>.<pid>.<time>.tmp`.
    if (name.startsWith('flutter_secure_storage.dat.')) return true;
  }
  return false;
}

String joinPath(String a, String b) {
  final separator = Platform.pathSeparator;
  if (a.endsWith('/') || a.endsWith(separator)) return '$a$b';
  return '$a$separator$b';
}

String _canonical(String path) {
  var absolute = File(path).absolute.uri.normalizePath().toFilePath();
  while (absolute.length > 1 && (absolute.endsWith('/') || absolute.endsWith(r'\'))) {
    // Keep a bare drive root such as `C:\` intact.
    if (RegExp(r'^[A-Za-z]:[\\/]$').hasMatch(absolute)) break;
    absolute = absolute.substring(0, absolute.length - 1);
  }
  return Platform.isWindows ? absolute.toLowerCase() : absolute;
}

bool samePath(String a, String b) => _canonical(a) == _canonical(b);

/// True when [child] is [parent] or lies below it.
bool isWithin(String parent, String child) {
  final p = _canonical(parent), c = _canonical(child);
  if (p == c) return true;
  final prefix = p.endsWith('/') || p.endsWith(r'\') ? p : '$p${Platform.pathSeparator}';
  return c.startsWith(Platform.isWindows ? prefix.toLowerCase() : prefix);
}

String? _argument(List<String> args) {
  for (final a in args) {
    if (a.startsWith('--data-dir=')) {
      final value = a.substring('--data-dir='.length).trim();
      if (value.isNotEmpty) return value;
    }
  }
  return null;
}

/// Resolves the data folder and finishes a move requested by the previous run, before any store opens a file.
DataLocation resolveDataLocation({
  required String systemDir,
  Map<String, String>? environment,
  List<String> args = const [],
}) {
  final env = environment ?? Platform.environment;
  final root = env[DataLocation.portableEnvironment];
  final portableRoot = root != null && root.trim().isNotEmpty && Directory(root).isAbsolute ? root : null;
  final bootstrap = portableRoot == null ? systemDir : joinPath(portableRoot, DataLocation.portableFolder);
  final override = _argument(args);
  if (override != null) {
    final dir = Directory(override).absolute;
    dir.createSync(recursive: true);
    return DataLocation(
      bootstrap: bootstrap,
      path: dir.path,
      system: systemDir,
      portableRoot: portableRoot,
      overridden: true,
    );
  }
  // The record beside the data is the only one: an installed copy and a portable one keep separate
  // folders, so neither reads nor writes the other's (docs/DATA_DIRECTORY.md §2).
  final pointer = _readPointer(bootstrap);
  // Paths in this record are stored relative to the portable root, or to the folder itself.
  final base = portableRoot ?? bootstrap;
  var path = pointer?.path == null ? bootstrap : _absolute(pointer!.path!, base);
  var error = pointer?.error;
  if (pointer?.pending case final pending?) {
    final from = _absolute(pending.from, base);
    final to = _absolute(pending.to, base);
    final failure = pending.move ? _move(from, to) : _use(to);
    path = failure == null ? to : from;
    error = failure;
    // The outcome replaces the request in the same record, or the next start repeats and conflicts.
    _writePointer(bootstrap, path: path, portableRoot: portableRoot, renderer: pointer?.renderer, error: failure);
    if (failure == null && pending.move) _removeCopied(from, to);
  }
  // The two install forms keep separate folders: a portable copy never reads or writes the default
  // one. Its launcher supplies the portable root, and Windows relaunches through that launcher.
  if (samePath(path, bootstrap)) Directory(bootstrap).createSync(recursive: true);
  return DataLocation(
    bootstrap: bootstrap,
    path: path,
    system: systemDir,
    portableRoot: portableRoot,
    lastError: error,
  );
}

String _absolute(String stored, String base) {
  final dir = Directory(stored);
  if (dir.isAbsolute) return stored;
  // A File URI, unlike a Directory one, has no trailing separator.
  return File(joinPath(base, stored)).absolute.uri.normalizePath().toFilePath();
}

typedef _Pointer = ({
  String? path,
  String? renderer,
  ({String from, String to, bool move})? pending,
  DataMoveError? error,
});

_Pointer? _readPointer(String bootstrap) {
  final file = File(joinPath(bootstrap, DataLocation.pointerName));
  if (!file.existsSync()) return null;
  try {
    final json = jsonDecode(file.readAsStringSync());
    if (json is! Map) return null;
    final path = json['path'];
    final renderer = json['renderer'];
    final pending = json['pending'];
    ({String from, String to, bool move})? request;
    if (pending is Map && pending['from'] is String && pending['to'] is String) {
      request = (from: pending['from'] as String, to: pending['to'] as String, move: pending['mode'] != 'use');
    }
    return (
      path: path is String && path.isNotEmpty ? path : null,
      renderer: renderer is String ? renderer : null,
      pending: request,
      error: DataMoveError.fromJson(json['error']),
    );
  } on Object {
    // An unreadable pointer is treated as absent; the default folder still holds its own data.
    return null;
  }
}

String _stored(String path, String? portableRoot) {
  if (portableRoot != null && isWithin(portableRoot, path) && !samePath(portableRoot, path)) {
    final root = _canonical(portableRoot);
    final full = File(path).absolute.uri.normalizePath().toFilePath();
    return full.substring(root.length).replaceFirst(RegExp(r'^[\\/]+'), '');
  }
  return path;
}

void _writePointer(
  String bootstrap, {
  required String path,
  String? portableRoot,
  String? renderer,
  ({String from, String to, bool move})? pending,
  DataMoveError? error,
}) {
  final file = File(joinPath(bootstrap, DataLocation.pointerName));
  final local = samePath(path, bootstrap);
  // Nothing to record: the data is this folder and no renderer or request needs mirroring.
  if (local && pending == null && error == null && renderer == null) {
    if (file.existsSync()) file.deleteSync();
    return;
  }
  final json = {
    'schemaVersion': 1,
    if (!local) 'path': _stored(path, portableRoot),
    'renderer': ?renderer,
    if (pending != null)
      'pending': {
        'from': _stored(pending.from, portableRoot),
        'to': _stored(pending.to, portableRoot),
        'mode': pending.move ? 'move' : 'use',
      },
    if (error != null) 'error': error.toJson(),
  };
  Directory(bootstrap).createSync(recursive: true);
  final tmp = File('${file.path}.$pid.tmp');
  tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(json), flush: true);
  tmp.renameSync(file.path);
}

Iterable<(File, String)> _files(String root) sync* {
  final dir = Directory(root);
  if (!dir.existsSync()) return;
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final relative = entity.path.substring(dir.path.length).replaceFirst(RegExp(r'^[\\/]+'), '');
    if (_staysBehind(relative)) continue;
    yield (entity, relative);
  }
}

Digest _digest(File file) => sha256.convert(file.readAsBytesSync());

DataMoveError? _use(String to) {
  try {
    Directory(to).createSync(recursive: true);
    return null;
  } on FileSystemException catch (e) {
    return DataMoveError(DataMoveErrorCode.unavailable, e.osError?.message ?? e.message);
  }
}

DataMoveError? _move(String from, String to) {
  final created = <File>[];
  final createdDirs = <Directory>[];
  DataMoveError fail(DataMoveErrorCode code, [String detail = '']) {
    for (final file in created.reversed) {
      try {
        file.deleteSync();
      } on FileSystemException {
        // Best effort; the source is untouched either way.
      }
    }
    for (final dir in createdDirs.reversed) {
      try {
        if (dir.existsSync() && dir.listSync().isEmpty) dir.deleteSync();
      } on FileSystemException {
        // Same as above.
      }
    }
    return DataMoveError(code, detail);
  }

  try {
    final target = Directory(to);
    if (!target.existsSync()) {
      target.createSync(recursive: true);
      createdDirs.add(target);
    }
    final sources = _files(from).toList();
    for (final (_, relative) in sources) {
      if (File(joinPath(to, relative)).existsSync()) return fail(DataMoveErrorCode.conflict, relative);
    }
    for (final (source, relative) in sources) {
      final copy = File(joinPath(to, relative));
      final parent = copy.parent;
      if (!parent.existsSync()) {
        // Remember each new level so a failure can remove what this move made.
        final missing = <Directory>[];
        for (var d = parent; !d.existsSync(); d = d.parent) {
          missing.add(d);
        }
        parent.createSync(recursive: true);
        createdDirs.addAll(missing.reversed);
      }
      source.copySync(copy.path);
      created.add(copy);
      if (copy.lengthSync() != source.lengthSync() || _digest(copy) != _digest(source)) {
        return fail(DataMoveErrorCode.verifyFailed, relative);
      }
    }
    return null;
  } on FileSystemException catch (e) {
    return fail(DataMoveErrorCode.copyFailed, e.osError?.message ?? e.message);
  }
}

/// After the pointer names the new folder, the old copies are removed; anything left is harmless.
void _removeCopied(String from, String to) {
  for (final (source, relative) in _files(from).toList()) {
    if (!File(joinPath(to, relative)).existsSync()) continue;
    try {
      source.deleteSync();
    } on FileSystemException {
      // A locked file stays behind; the data already lives in the new folder.
    }
  }
  final root = Directory(from);
  if (!root.existsSync()) return;
  final dirs = root.listSync(recursive: true, followLinks: false).whereType<Directory>().toList()
    ..sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final dir in dirs) {
    try {
      if (dir.listSync().isEmpty) dir.deleteSync();
    } on FileSystemException {
      // Leave it.
    }
  }
}

enum DataTargetProblem { same, nested, notWritable }

/// What choosing [chosen] would mean: the folder that would hold the data and whether it already does.
sealed class DataTarget {
  const DataTarget();
}

class DataTargetOk extends DataTarget {
  const DataTargetOk(this.path, {required this.existing});

  final String path;

  /// The folder already holds Sshairy data, which is then used as it is.
  final bool existing;
}

class DataTargetRejected extends DataTarget {
  const DataTargetRejected(this.problem);

  final DataTargetProblem problem;
}

const _dataMarkers = [
  'hosts.json',
  'keys.json',
  'trust.json',
  'snippets.json',
  'local_terminals.json',
  'forwards.json',
  'transfers.json',
  'edits.json',
  'workspace.json',
  'ai_conversations.json',
  'command_history.json',
  'settings.json',
];

bool _hasData(String dir) => _dataMarkers.any((name) => File(joinPath(dir, name)).existsSync());

/// Checks a folder the user picked. Empty folders are used directly; other non-empty folders get a
/// `sshairy-data` subfolder so the app never mixes its files with someone else's.
DataTarget inspectDataTarget(DataLocation current, String chosen) {
  var target = Directory(chosen).absolute.path;
  final dir = Directory(target);
  var existing = false;
  // The default folder holds the pointer file, which must not count as someone else's files.
  if (samePath(target, current.bootstrap)) {
    if (samePath(target, current.path)) return const DataTargetRejected(DataTargetProblem.same);
    return DataTargetOk(current.bootstrap, existing: false);
  }
  if (dir.existsSync()) {
    if (_hasData(target)) {
      existing = true;
    } else if (dir.listSync().isNotEmpty) {
      target = joinPath(target, DataLocation.portableFolder);
      existing = _hasData(target);
    }
  }
  if (samePath(target, current.path)) return const DataTargetRejected(DataTargetProblem.same);
  if (isWithin(current.path, target) || isWithin(target, current.path)) {
    // Moving to the default folder is allowed even though the pointer lives there.
    if (!samePath(target, current.bootstrap)) return const DataTargetRejected(DataTargetProblem.nested);
  }
  try {
    final probeDir = Directory(target);
    final made = !probeDir.existsSync();
    probeDir.createSync(recursive: true);
    final probe = File(joinPath(probeDir.path, '.sshairy-write-test-$pid'));
    probe.writeAsStringSync('');
    probe.deleteSync();
    // The move creates it again; a cancelled choice leaves nothing behind.
    if (made) probeDir.deleteSync();
  } on FileSystemException {
    return const DataTargetRejected(DataTargetProblem.notWritable);
  }
  return DataTargetOk(target, existing: existing && !samePath(target, current.bootstrap));
}

/// Records the move for the next start; the caller then restarts through the normal close path.
void requestDataMove(DataLocation current, String target, {required bool useExisting, String? renderer}) {
  final toDefault = samePath(target, current.bootstrap);
  _writePointer(
    current.bootstrap,
    path: current.path,
    portableRoot: current.portableRoot,
    renderer: renderer,
    pending: (from: current.path, to: toDefault ? current.bootstrap : target, move: !useExisting),
  );
}

/// Drops a pointer that names a missing folder, so the next start uses the default one again.
void resetDataLocation(DataLocation current) {
  final file = File(current.pointerFile);
  if (file.existsSync()) file.deleteSync();
}

/// Mirrors the renderer for the native runner, which reads this record before a settings file (ADR-11).
/// It is written beside the data, so the native runner never has to guess which folder holds it.
void mirrorRenderer(DataLocation current, String renderer) {
  if (current.overridden) return;
  final local = samePath(current.path, current.bootstrap);
  // An installed copy whose data is the default folder needs no record: its settings file names it.
  if (local && current.portableRoot == null) return;
  final system = current.system;
  // A portable copy using the default folder leaves no folder beside its launcher and never writes there.
  if (!local && system != null && samePath(current.path, system)) return;
  final pointer = _readPointer(current.bootstrap);
  if (pointer?.renderer == renderer && pointer?.pending == null && local == (pointer?.path == null)) return;
  final base = current.portableRoot ?? current.bootstrap;
  _writePointer(
    current.bootstrap,
    path: current.path,
    portableRoot: current.portableRoot,
    renderer: renderer,
    // A move requested in this run (its restart was cancelled) still happens at the next start.
    pending: switch (pointer?.pending) {
      null => null,
      final p => (from: _absolute(p.from, base), to: _absolute(p.to, base), move: p.move),
    },
    error: pointer?.error,
  );
}
