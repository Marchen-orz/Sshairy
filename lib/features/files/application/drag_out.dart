import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../../../platform/file_drag_out.dart';
import 'file_ops.dart';
import 'file_systems.dart';

/// Native Windows drag-out adapter; overridden in widget tests to observe drag-out without Win32 OLE.
final fileDragOutProvider = Provider<FileDragOut>((_) => FileDragOut.instance);

/// Bound per docs/MODULES.md §4: directories expand up to 10 000 entries before starting virtual drag-out.
const maxDragOutItems = 10000;
const _maxDragOutDepth = 32;
// Win32 FILEDESCRIPTORW.cFileName holds MAX_PATH (260) UTF-16 code units including the NUL terminator.
const _maxWinRelativePathUnits = 259;

/// Collected virtual items ready for `CFSTR_FILEDESCRIPTORW` alongside the matching remote paths to read on drop.
class CollectedDragOut {
  const CollectedDragOut(this.items, this.remotePaths, {this.truncated = false});

  final List<FileDragOutItem> items;
  final List<String> remotePaths;
  final bool truncated;
}

/// Walks [entries] under [basePath] on [fs] into Windows-safe relative paths for virtual drag-out.
/// Regular files require no extra SFTP round-trips; directories are traversed breadth-first up to [maxItems].
/// Symlinks and names illegal on Windows (or exceeding `MAX_PATH`) are skipped.
Future<CollectedDragOut> collectDragOutItems(
  FileSystem fs,
  String basePath,
  List<FileEntry> entries, {
  int maxItems = maxDragOutItems,
  int maxDepth = _maxDragOutDepth,
  CancellationToken? cancel,
}) async {
  final items = <FileDragOutItem>[];
  final remotePaths = <String>[];
  var truncated = false;
  final queue = <({String remoteDir, String relDir, int depth})>[];

  void addEntry(FileEntry entry, String remotePath, String relPath, int depth) {
    if (items.length >= maxItems) {
      truncated = true;
      return;
    }
    if (entry.kind == FileKind.link || entry.kind == FileKind.other) return;
    if (!validCopyName(entry.name, PathStyle.windows)) return;
    if (relPath.length > _maxWinRelativePathUnits) return;
    final isDir = entry.kind == FileKind.directory;
    items.add(
      FileDragOutItem(
        relativePath: relPath,
        isDir: isDir,
        size: isDir ? null : entry.size,
        modifiedMs: entry.modified?.toUtc().millisecondsSinceEpoch,
      ),
    );
    remotePaths.add(remotePath);
    if (isDir && depth < maxDepth) {
      queue.add((remoteDir: remotePath, relDir: relPath, depth: depth + 1));
    }
  }

  for (final entry in entries) {
    if (cancel?.isCancelled ?? false) break;
    addEntry(entry, fs.style.join(basePath, entry.name), entry.name, 0);
  }

  var cursor = 0;
  while (cursor < queue.length && !truncated) {
    if (cancel?.isCancelled ?? false) break;
    final dir = queue[cursor++];
    final children = await fs.list(dir.remoteDir);
    if (cancel?.isCancelled ?? false) break;
    for (final child in children) {
      addEntry(child, fs.style.join(dir.remoteDir, child.name), '${dir.relDir}\\${child.name}', dir.depth);
      if (truncated) break;
    }
  }

  return CollectedDragOut(items, remotePaths, truncated: truncated);
}

/// Reads dragged remote files on demand through a dedicated [FsHandle] and releases it once Windows ends the drag.
class FsDragOutSource implements FileDragOutStreamSource {
  FsDragOutSource(this._handle, this._remotePaths);

  final FsHandle _handle;
  final List<String> _remotePaths;
  var _disposed = false;

  @override
  Stream<Uint8List> open(int index) {
    if (_disposed || index < 0 || index >= _remotePaths.length) {
      return const Stream<Uint8List>.empty();
    }
    return _handle.fs.read(_remotePaths[index]);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _handle.release();
  }
}
