import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../foundation/file_system.dart';
import '../../connections/api.dart';
import '../../hosts/api.dart';
import 'file_ops.dart';
import 'file_systems.dart';

enum BrowserStatus { idle, connecting, ready, failed, lost }

enum FileSort { name, modified, size }

bool _sameEntries(List<FileEntry> a, List<FileEntry> b) {
  if (a.length != b.length) return false;
  final byName = {for (final entry in b) entry.name: entry};
  for (final entry in a) {
    final other = byName[entry.name];
    if (other == null ||
        !entry.sameAs(other) ||
        entry.mode != other.mode ||
        entry.owner != other.owner ||
        entry.group != other.group ||
        entry.linkToDir != other.linkToDir) {
      return false;
    }
  }
  return true;
}

bool _sameNames(List<FileEntry> a, List<FileEntry> b) {
  if (a.length != b.length) return false;
  final kinds = {for (final entry in b) entry.name: entry.kind};
  return a.every((entry) => kinds[entry.name] == entry.kind);
}

/// What one pane browses, on its own SFTP channel (docs/CONTRACTS.md §2): disposing the browser releases it.
class FileBrowser extends ChangeNotifier {
  FileBrowser(this._connections, {this.showHidden = false});

  final ConnectionManager _connections;

  /// Null for this computer.
  Host? host;
  FileLocation? location;
  FsHandle? _locationHandle;
  FileSystem? fs;
  TransportLease? _lease;
  BrowserStatus status = BrowserStatus.idle;
  ConnectError? connectError;

  String path = '';
  List<FileEntry> entries = const [];
  FsError? listError;
  var loading = false;
  final _back = <String>[], _forward = <String>[];

  bool showHidden;
  String filter = '';
  FileSort sort = FileSort.name;
  var descending = false;

  /// Names in [path].
  Set<String> selected = {};
  String? _anchor;

  /// Results of a load or connect that has since been replaced are dropped.
  var _generation = 0;
  var _loads = 0;
  var _disposed = false;
  var _suspended = false;
  var _operations = 0;
  Timer? _refreshPulse;
  final _folderChanges = StreamController<String>.broadcast(sync: true);

  /// A quiet read that found a different listing shows the refresh bar briefly; an unchanged one stays still.
  static const quietRefreshPulse = Duration(milliseconds: 500);

  /// Folders whose contents a move or delete here just changed, whether or not they are the one listed.
  Stream<String> get folderChanges => _folderChanges.stream;

  bool get refreshingQuietly => _refreshPulse?.isActive ?? false;

  bool get local => host == null && location == null;
  bool get suspended => _suspended;
  bool get ready => status == BrowserStatus.ready && fs != null && (location?.current ?? true);
  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;
  PathStyle get style => fs?.style ?? (local ? localFiles.style : PathStyle.posix);

  /// Directories first, then by [sort]; hidden files and the filter applied.
  List<FileEntry> get visible {
    final f = filter.toLowerCase();
    final out = [
      for (final e in entries)
        if ((showHidden || !e.hidden) && (f.isEmpty || e.name.toLowerCase().contains(f))) e,
    ];
    int by(FileEntry a, FileEntry b) => switch (sort) {
      FileSort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      FileSort.modified => (a.modified ?? DateTime(0)).compareTo(b.modified ?? DateTime(0)),
      FileSort.size => (a.size ?? -1).compareTo(b.size ?? -1),
    };
    out.sort((a, b) {
      if (a.browsable != b.browsable) return a.browsable ? -1 : 1;
      final c = by(a, b);
      return descending ? -c : c;
    });
    return out;
  }

  List<FileEntry> get selection => [
    for (final e in visible)
      if (selected.contains(e.name)) e,
  ];

  String pathOf(FileEntry e) => style.join(path, e.name);

  /// Where a transfer to or from this pane goes when it is a linked device rather than a host.
  (FileLocation, PathStyle)? get placement => location == null ? null : (location!, style);

  /// Starts over on [target] (null for this computer). A host connects through the shared transport, so a
  /// terminal already logged in means no second password.
  Future<void> open(Host? target, ConnectPrompts prompts, {String? at}) => _open(target, prompts, at: at);

  Future<void> openLocation(FileLocation location, {String? at}) =>
      _open(null, const NoPrompts(), at: at, location: location);

  Future<void> _open(
    Host? target,
    ConnectPrompts prompts, {
    String? at,
    bool restoring = false,
    FileLocation? location,
  }) async {
    if (_disposed) return;
    _closeFs();
    _suspended = false;
    host = target;
    this.location = location;
    final gen = ++_generation;
    status = BrowserStatus.connecting;
    connectError = null;
    entries = const [];
    selected = {};
    loading = false;
    listError = null;
    if (!restoring) {
      path = at ?? '';
      filter = '';
      _back.clear();
      _forward.clear();
    }
    _notify();
    try {
      if (location != null) {
        final handle = await location.acquire();
        if (gen != _generation || _disposed) {
          handle.release();
          return;
        }
        _locationHandle = handle;
        fs = handle.fs;
      } else if (target == null) {
        fs = localFiles;
      } else {
        final (lease, opened) = await _connections.open(
          target,
          prompts,
          (l) => l.openFiles(),
          purpose: LeasePurpose.files,
        );
        if (gen != _generation || _disposed) {
          opened.close().whenComplete(lease.release).ignore();
          return;
        }
        _lease = lease;
        fs = opened;
        lease.done.whenComplete(() {
          if (gen == _generation && !_disposed) {
            status = BrowserStatus.lost;
            _notify();
          }
        }).ignore();
      }
      status = BrowserStatus.ready;
      final opened = fs!;
      final preferred = at ?? await _startDirectory(opened, target);
      if (gen != _generation) return;
      final start = preferred ?? await opened.home();
      if (!await _load(start, gen) && preferred != null && gen == _generation) await _load(await opened.home(), gen);
    } on ConnectError catch (e) {
      if (gen != _generation) return;
      status = BrowserStatus.failed;
      connectError = e;
      _notify();
    } on FsError catch (e) {
      if (gen != _generation) return;
      listError = e;
      if (location != null && fs == null) status = BrowserStatus.failed;
      _notify();
    }
  }

  /// The host's start directory resolved, so `~` works. A bastion's virtual folders may refuse realpath or stat, so an
  /// absolute path is still listed as written; when that fails too, the pane falls back to home.
  static Future<String?> _startDirectory(FileSystem fs, Host? target) async {
    final wanted = target?.filesDirectory;
    if (wanted == null) return null;
    try {
      return await fs.resolve(wanted);
    } on FsError {
      return wanted.startsWith('/') ? wanted : null;
    }
  }

  void checkLocation() {
    if (location?.current != false || status == BrowserStatus.lost) return;
    _closeFs();
    status = BrowserStatus.lost;
    loading = false;
    entries = const [];
    selected = {};
    _notify();
  }

  /// Releases only the browsing channel. Transfers and editors own independent resources.
  /// A mutation must finish before the page retries its idle cleanup.
  bool suspend() {
    if (_operations != 0) return false;
    if (_disposed || (status == BrowserStatus.idle && !_suspended)) return true;
    _closeFs();
    _suspended = true;
    status = BrowserStatus.idle;
    entries = const [];
    selected = {};
    _anchor = null;
    loading = false;
    connectError = null;
    listError = null;
    _notify();
    return true;
  }

  /// An unopened pane stays unopened; the other metadata survives idle release.
  Future<void> resume(ConnectPrompts prompts) async {
    if (!_suspended || _disposed) return;
    await _open(host, prompts, at: path.isEmpty ? null : path, restoring: true, location: location);
  }

  /// Back where it was, after the connection dropped.
  Future<void> reconnect(ConnectPrompts prompts) =>
      _open(host, prompts, at: path.isEmpty ? null : path, location: location);

  /// A typed path is resolved first, so `~` and `..` work and a mistyped path changes nothing.
  Future<FsError?> goTyped(String typed) async {
    final fs = this.fs;
    if (fs == null) return null;
    try {
      final resolved = await fs.resolve(typed.trim());
      return await go(resolved) ? null : listError;
    } on FsError catch (e) {
      return e;
    }
  }

  Future<bool> go(String to, {bool quiet = false}) async {
    final from = path;
    final ok = await _load(to, _generation, quiet: quiet);
    if (ok && from != to) {
      _remember(_back, from);
      _forward.clear();
      _notify();
    }
    return ok;
  }

  Future<void> enter(FileEntry e) => go(pathOf(e));
  Future<void> up() => go(style.parent(path));

  void _remember(List<String> history, String path) {
    history.add(path);
    if (history.length > 100) history.removeAt(0);
  }

  Future<void> back() async {
    if (_back.isEmpty) return;
    final to = _back.last, from = path;
    if (await _load(to, _generation)) {
      _back.removeLast();
      _remember(_forward, from);
      _notify();
    }
  }

  Future<void> forward() async {
    if (_forward.isEmpty) return;
    final to = _forward.last, from = path;
    if (await _load(to, _generation)) {
      _forward.removeLast();
      _remember(_back, from);
      _notify();
    }
  }

  /// Ignore automatic reads still in flight without disturbing a manual load.
  void discardQuietLoads() => _loads++;

  /// A [quiet] read stays in the background until it finds a change.
  Future<void> refresh({bool quiet = false}) => _load(path, _generation, keepSelection: true, quiet: quiet);

  Future<bool> _load(String to, int gen, {bool keepSelection = false, bool quiet = false}) async {
    final fs = this.fs;
    if (fs == null || gen != _generation || location?.current == false) return false;
    final seq = ++_loads;
    if (!quiet) {
      loading = true;
      _notify();
    }
    var differs = !quiet;
    try {
      final list = await fs.list(to);
      // A quiet read is dropped once any later read has started: it is only a guess at what the user wants to see.
      if (gen != _generation || (quiet && seq != _loads)) return false;
      final changed = to != path;
      if (quiet) {
        final listingChanged = changed || !_sameEntries(entries, list);
        if (!listingChanged && listError == null) return true;
        // A shell may rewrite its history file after every command, so metadata alone updates without the bar.
        if (changed || !_sameNames(entries, list)) {
          _refreshPulse?.cancel();
          _refreshPulse = Timer(quietRefreshPulse, _notify);
        }
      }
      differs = true;
      path = to;
      entries = list;
      listError = null;
      if (changed || !keepSelection) {
        selected = {};
        _anchor = null;
        filter = changed ? '' : filter;
      } else {
        selected = selected.intersection({for (final e in list) e.name});
      }
      return true;
    } on FsError catch (e) {
      if (gen == _generation && !(quiet && seq != _loads)) {
        differs = true;
        listError = e;
      }
      return false;
    } finally {
      if (gen == _generation) {
        if (!quiet) loading = false;
        if (differs) _notify();
      }
    }
  }

  void setSort(FileSort s) {
    descending = sort == s ? !descending : false;
    sort = s;
    _notify();
  }

  void setFilter(String f) {
    filter = f;
    _notify();
  }

  void setShowHidden(bool value) {
    if (showHidden == value) return;
    showHidden = value;
    _notify();
  }

  void toggleHidden() => setShowHidden(!showHidden);

  /// Click semantics: plain replaces, [toggle] (Ctrl/Cmd) adds or removes, [range] (Shift) extends from the anchor.
  void select(String name, {bool toggle = false, bool range = false}) {
    final names = visible.map((e) => e.name).toList();
    if (range && _anchor != null && names.contains(_anchor)) {
      final a = names.indexOf(_anchor!), b = names.indexOf(name);
      final span = names.sublist(a < b ? a : b, (a < b ? b : a) + 1);
      selected = toggle ? {...selected, ...span} : span.toSet();
    } else if (toggle) {
      selected = selected.contains(name) ? ({...selected}..remove(name)) : {...selected, name};
      _anchor = name;
    } else {
      selected = {name};
      _anchor = name;
    }
    _notify();
  }

  void selectAll() {
    selected = {for (final e in visible) e.name};
    _notify();
  }

  void clearSelection() {
    selected = {};
    _notify();
  }

  /// Each operation returns the failure, or null; the listing is refreshed either way.
  Future<Object?> mkdir(String name) => _op(() async {
    if (badName(name, style) != null) throw const OpFailure('badName');
    await fs!.mkdir(style.join(path, name.trim()));
    selected = {name.trim()};
  });

  /// Renames [e] of folder [from], whatever the pane shows by now.
  Future<Object?> rename(FileEntry e, String name, {required String from}) => _op(() async {
    if (badName(name, style) != null) throw const OpFailure('badName');
    if (name.trim() == e.name) return;
    await fs!.rename(style.join(from, e.name), style.join(from, name.trim()));
    if (path == from) selected = {name.trim()};
    _changedFolder(from);
  });

  /// Moves [items] of folder [from] into [targetDir] using same-filesystem renames. The pane may show another
  /// folder by now, or go to one meanwhile, so nothing here follows [path].
  Future<Object?> moveTo(List<FileEntry> items, String targetDir, {required String from}) => _op(() async {
    if (!canMoveEntriesTo(this, items, targetDir, from: from)) return;
    final fs = this.fs!, style = this.style;
    final moved = <String>{};
    try {
      for (final e in items) {
        await fs.rename(style.join(from, e.name), style.join(targetDir, e.name));
        moved.add(e.name);
      }
    } finally {
      if (moved.isNotEmpty) {
        if (path == from) selected = selected.difference(moved);
        _changedFolder(from);
        _changedFolder(targetDir);
      }
    }
  });

  /// Deletes [items] of folder [from], whatever the pane shows by now.
  Future<Object?> delete(List<FileEntry> items, {required String from}) => _op(() async {
    final fs = this.fs!, style = this.style;
    try {
      for (final e in items) {
        await deleteTree(fs, style.join(from, e.name), e);
      }
    } finally {
      _changedFolder(from);
    }
  });

  Future<Object?> chmod(FileEntry e, int mode, {required String from}) =>
      _op(() => fs!.chmod(style.join(from, e.name), mode));

  Future<Object?> _op(Future<void> Function() run) async {
    if (!ready) return const FsError(FsFailure.lost);
    final gen = _generation;
    _operations++;
    try {
      Object? failure;
      try {
        await run();
      } on FsError catch (e) {
        failure = e;
      } on OpFailure catch (e) {
        failure = e;
      }
      if (gen == _generation) await refresh();
      return failure;
    } finally {
      _operations--;
    }
  }

  void _changedFolder(String dir) {
    if (!_disposed) _folderChanges.add(dir);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _closeFs() {
    _refreshPulse?.cancel();
    _refreshPulse = null;
    _generation++;
    final fs = this.fs, lease = _lease, handle = _locationHandle;
    this.fs = null;
    _lease = null;
    _locationHandle = null;
    handle?.release();
    if (fs != null && lease != null) fs.close().whenComplete(lease.release).ignore();
  }

  @override
  void dispose() {
    _disposed = true;
    _folderChanges.close();
    _closeFs();
    super.dispose();
  }
}

String _normMovePath(String path, PathStyle style) {
  var p = style == PathStyle.windows ? path.replaceAll('/', r'\') : path;
  while (p.length > 1 && p.endsWith(style.separator)) {
    if (style == PathStyle.windows && p.length == 3 && p[1] == ':') break;
    p = p.substring(0, p.length - 1);
  }
  return style == PathStyle.windows ? p.toLowerCase() : p;
}

bool _sameMovePath(String a, String b, PathStyle style) => _normMovePath(a, style) == _normMovePath(b, style);

bool _isDescendantMovePath(String candidate, String dir, PathStyle style) {
  final c = _normMovePath(candidate, style);
  final d = _normMovePath(dir, style);
  if (c == d) return false;
  final sep = style.separator;
  final prefix = d.endsWith(sep) ? d : '$d$sep';
  return c.startsWith(prefix);
}

/// Whether [items] of folder [from] in [browser] can be moved into [targetDir] without hitting itself or a descendant.
bool canMoveEntriesTo(FileBrowser browser, List<FileEntry> items, String targetDir, {required String from}) {
  if (!browser.ready || items.isEmpty || targetDir.isEmpty) return false;
  final style = browser.style;
  if (_sameMovePath(targetDir, from, style)) return false;
  for (final e in items) {
    final src = style.join(from, e.name);
    if (_sameMovePath(src, targetDir, style)) return false;
    if (e.browsable && _isDescendantMovePath(targetDir, src, style)) return false;
    final dst = style.join(targetDir, e.name);
    if (_sameMovePath(dst, src, style)) return false;
  }
  return true;
}
