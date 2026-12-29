import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/cancellation.dart';
import '../../../foundation/data_dir.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/json_file.dart';
import '../../connections/api.dart';
import '../../hosts/api.dart';
import '../domain/folder_sync.dart';
import 'file_ops.dart';
import 'file_systems.dart';
import 'transfers.dart' show maxScanDepth, maxScanEntries;

final folderSyncsProvider = NotifierProvider<FolderSyncStore, List<FolderSyncProfile>>(FolderSyncStore.new);

/// Owns `folder_syncs.json`: saved folder sync pairs, their preferred mode and exclusion rules.
/// Only stores HostIds, paths, labels and filter settings — never credentials or secrets.
class FolderSyncStore extends Notifier<List<FolderSyncProfile>> {
  static const maxProfiles = 100;

  late final _file = JsonFile(
    '${ref.read(dataDirProvider)}/folder_syncs.json',
    backups: true,
    validate: (json) {
      if (json['profiles'] is! List) throw const FormatException('invalid folder sync profiles');
      final ids = <String>{};
      for (final entry in json['profiles'] as List) {
        final profile = FolderSyncProfile.fromJson((entry as Map).cast<String, dynamic>());
        profile.validate();
        if (!ids.add(profile.id)) throw const FormatException('duplicate folder sync profile');
      }
    },
  );
  Future<void> _pending = Future.value();

  JsonFile get storage => _file;

  @override
  List<FolderSyncProfile> build() => List.unmodifiable([
    for (final entry in _file.read()?['profiles'] as List<dynamic>? ?? const [])
      FolderSyncProfile.fromJson((entry as Map).cast<String, dynamic>()),
  ]);

  Future<void> get saved => _pending.then((_) => _file.idle);

  FolderSyncProfile? byId(String id) => state.where((p) => p.id == id).firstOrNull;

  /// Finds an existing favorite matching [a] and [b], preferring the exact left/right order.
  FolderSyncProfile? findForEndpoints(SyncEndpoint a, SyncEndpoint b) =>
      state.where((p) => p.matchesExactOrder(a, b)).firstOrNull ??
      state.where((p) => p.matchesEndpoints(a, b)).firstOrNull;

  Future<void> _change(List<FolderSyncProfile> Function() change) {
    final next = _pending.then((_) async {
      final items = change();
      await _file.write({
        'schemaVersion': 1,
        'profiles': [for (final p in items) p.toJson()],
      });
      state = List.unmodifiable(items);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  /// Creates or updates [profile]. Returns false if the store is already at [maxProfiles].
  Future<bool> save(FolderSyncProfile profile) async {
    profile.validate();
    var ok = true;
    await _change(() {
      final index = state.indexWhere((p) => p.id == profile.id);
      if (index < 0 && state.length >= maxProfiles) {
        ok = false;
        return state;
      }
      return index < 0 ? [...state, profile] : ([...state]..[index] = profile);
    });
    return ok;
  }

  Future<void> delete(String id) => _change(
    () => [
      for (final p in state)
        if (p.id != id) p,
    ],
  );

  Future<void> markSynced(String id, DateTime at) => _change(
    () => [
      for (final p in state)
        if (p.id == id) p.copyWith(lastSyncedAt: at) else p,
    ],
  );
}

/// Snapshot of one scanned directory root.
class SyncScanResult {
  const SyncScanResult({
    required this.resolvedRoot,
    required this.nodes,
    required this.skipped,
    required this.excludedCount,
    required this.skippedLinks,
  });

  final String resolvedRoot;
  final Map<String, SyncNode> nodes;

  /// Paths of links and excluded entries, which [nodes] leaves out.
  final Set<String> skipped;
  final int excludedCount;
  final int skippedLinks;
}

class SyncScanProgress {
  const SyncScanProgress({required this.leftEntries, required this.rightEntries, this.currentPath = ''});

  final int leftEntries;
  final int rightEntries;
  final String currentPath;
}

class SyncItemFailure {
  const SyncItemFailure({required this.relPath, required this.code, this.detail = ''});

  final String relPath;
  final String code;
  final String detail;
}

class SyncRunProgress {
  const SyncRunProgress({
    required this.completedItems,
    required this.totalItems,
    required this.completedBytes,
    required this.totalBytes,
    required this.currentPath,
    required this.currentAction,
    this.failedCount = 0,
  });

  final int completedItems;
  final int totalItems;
  final int completedBytes;
  final int totalBytes;
  final String currentPath;
  final SyncAction currentAction;
  final int failedCount;
}

class SyncRunResult {
  const SyncRunResult({
    required this.copiedToRight,
    required this.copiedToLeft,
    required this.createdDirs,
    required this.deleted,
    required this.bytesTransferred,
    required this.failures,
    required this.cancelled,
  });

  final int copiedToRight;
  final int copiedToLeft;
  final int createdDirs;
  final int deleted;
  final int bytesTransferred;
  final List<SyncItemFailure> failures;
  final bool cancelled;

  int get succeeded => copiedToRight + copiedToLeft + createdDirs + deleted;
  bool get hasFailures => failures.isNotEmpty;
}

/// Result of comparing two folder endpoints, carrying resolved roots and scanned snapshots so changing
/// [SyncMode] or [SyncCompareBy] updates the plan immediately without re-scanning over SFTP.
class SyncComparison {
  const SyncComparison({
    required this.leftRoot,
    required this.rightRoot,
    required this.leftNodes,
    required this.rightNodes,
    required this.leftSkipped,
    required this.rightSkipped,
    required this.caseInsensitive,
    required this.excludedCount,
    required this.skippedLinks,
    required this.plan,
  });

  final String leftRoot;
  final String rightRoot;
  final Map<String, SyncNode> leftNodes;
  final Map<String, SyncNode> rightNodes;
  final Set<String> leftSkipped;
  final Set<String> rightSkipped;
  final bool caseInsensitive;
  final int excludedCount;
  final int skippedLinks;
  final SyncPlan plan;

  SyncComparison replan({required SyncMode mode, required SyncCompareBy compare}) => SyncComparison(
    leftRoot: leftRoot,
    rightRoot: rightRoot,
    leftNodes: leftNodes,
    rightNodes: rightNodes,
    leftSkipped: leftSkipped,
    rightSkipped: rightSkipped,
    caseInsensitive: caseInsensitive,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
    plan: planFolderSync(
      left: leftNodes,
      right: rightNodes,
      mode: mode,
      compare: compare,
      caseInsensitive: caseInsensitive,
      leftSkipped: leftSkipped,
      rightSkipped: rightSkipped,
      excludedCount: excludedCount,
      skippedLinks: skippedLinks,
    ),
  );

  SyncComparison withPlan(SyncPlan next) => SyncComparison(
    leftRoot: leftRoot,
    rightRoot: rightRoot,
    leftNodes: leftNodes,
    rightNodes: rightNodes,
    leftSkipped: leftSkipped,
    rightSkipped: rightSkipped,
    caseInsensitive: caseInsensitive,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
    plan: next,
  );
}

bool _isSameOrNestedPath(String a, String b, PathStyle style) {
  String norm(String p) {
    var out = p.trim();
    if (style == PathStyle.windows) {
      out = out.replaceAll('/', r'\').toLowerCase();
      while (out.length > 3 && out.endsWith(r'\')) {
        out = out.substring(0, out.length - 1);
      }
      return out;
    }
    while (out.length > 1 && out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  final na = norm(a), nb = norm(b);
  if (na == nb) return true;
  final sep = style.separator;
  final prefixA = na.endsWith(sep) ? na : '$na$sep';
  final prefixB = nb.endsWith(sep) ? nb : '$nb$sep';
  return nb.startsWith(prefixA) || na.startsWith(prefixB);
}

/// Scans one directory tree while pruning excluded folders before descending into them.
/// Links and special files are skipped rather than followed.
Future<SyncScanResult> scanSyncTree(
  FileSystem fs,
  String rootPath,
  SyncExclusions exclusions, {
  CancellationToken? cancel,
  void Function()? checkCurrent,
  void Function(int entries, String relPath)? onProgress,
}) async {
  void check() {
    if (cancel?.isCancelled ?? false) throw const OpFailure('cancelled');
    checkCurrent?.call();
  }

  check();
  final resolved = await fs.resolve(rootPath);
  check();
  final rootStat = await fs.stat(resolved);
  check();
  if (rootStat == null) throw const FsError(FsFailure.notFound);
  if (!rootStat.isDir) throw const OpFailure('notDirectory');

  final nodes = <String, SyncNode>{};
  final skipped = <String>{};
  var seen = 0;
  var excludedCount = 0;
  var skippedLinks = 0;
  final pending = <(String absPath, List<String> segments)>[(resolved, const [])];

  while (pending.isNotEmpty) {
    check();
    final (dir, segments) = pending.removeAt(0);
    final entries = await fs.list(dir);
    check();
    entries.sort((a, b) => a.name.compareTo(b.name));
    for (final entry in entries) {
      if (entry.name.isEmpty || entry.name == '.' || entry.name == '..') continue;
      final childSegments = [...segments, entry.name];
      final relPath = childSegments.join('/');
      switch (entry.kind) {
        case FileKind.directory:
          if (exclusions.matchesDirectory(entry.name, relPath)) {
            excludedCount++;
            skipped.add(relPath);
            continue;
          }
          if (++seen > maxScanEntries) throw const OpFailure('tooMany', '$maxScanEntries');
          if (childSegments.length > maxScanDepth) throw const OpFailure('tooDeep', '$maxScanDepth');
          nodes[relPath] = SyncNode(relPath: relPath, segments: childSegments, entry: entry);
          pending.add((fs.style.join(dir, entry.name), childSegments));
        case FileKind.file:
          if (exclusions.matchesFile(entry.name)) {
            excludedCount++;
            skipped.add(relPath);
            continue;
          }
          if (++seen > maxScanEntries) throw const OpFailure('tooMany', '$maxScanEntries');
          nodes[relPath] = SyncNode(relPath: relPath, segments: childSegments, entry: entry);
        case FileKind.link || FileKind.other:
          skippedLinks++;
          skipped.add(relPath);
      }
    }
    onProgress?.call(nodes.length, segments.join('/'));
  }

  return SyncScanResult(
    resolvedRoot: resolved,
    nodes: nodes,
    skipped: skipped,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
  );
}

/// Compares two open [FileSystem] roots directly (used by both [FolderSyncService] and unit tests).
Future<SyncComparison> compareSyncFileSystems({
  required FileSystem leftFs,
  required String leftPath,
  required FileSystem rightFs,
  required String rightPath,
  required bool sameMachine,
  required SyncMode mode,
  required SyncCompareBy compare,
  required SyncExclusions exclusions,
  CancellationToken? cancel,
  void Function()? checkCurrent,
  void Function(SyncScanProgress progress)? onProgress,
}) async {
  var leftCount = 0;
  var rightCount = 0;
  void notify(String current) =>
      onProgress?.call(SyncScanProgress(leftEntries: leftCount, rightEntries: rightCount, currentPath: current));

  late final SyncScanResult leftScan;
  late final SyncScanResult rightScan;
  if (sameMachine) {
    final resolvedLeft = await leftFs.resolve(leftPath);
    final resolvedRight = await rightFs.resolve(rightPath);
    if (_isSameOrNestedPath(resolvedLeft, resolvedRight, leftFs.style)) {
      throw const OpFailure('sameOrNestedFolder');
    }
    leftScan = await scanSyncTree(
      leftFs,
      resolvedLeft,
      exclusions,
      cancel: cancel,
      checkCurrent: checkCurrent,
      onProgress: (n, rel) {
        leftCount = n;
        notify(rel);
      },
    );
    rightScan = await scanSyncTree(
      rightFs,
      resolvedRight,
      exclusions,
      cancel: cancel,
      checkCurrent: checkCurrent,
      onProgress: (n, rel) {
        rightCount = n;
        notify(rel);
      },
    );
  } else {
    final scanCancel = CancellationToken();
    if (cancel != null) {
      if (cancel.isCancelled) {
        scanCancel.cancel();
      } else {
        unawaited(cancel.whenCancelled.then((_) => scanCancel.cancel()));
      }
    }
    Future<SyncScanResult> runScan(FileSystem fs, String path, void Function(int, String) onP) async {
      try {
        return await scanSyncTree(
          fs,
          path,
          exclusions,
          cancel: scanCancel,
          checkCurrent: checkCurrent,
          onProgress: onP,
        );
      } on Object {
        scanCancel.cancel();
        rethrow;
      }
    }

    final results = await Future.wait([
      runScan(leftFs, leftPath, (n, rel) {
        leftCount = n;
        notify(rel);
      }),
      runScan(rightFs, rightPath, (n, rel) {
        rightCount = n;
        notify(rel);
      }),
    ], eagerError: true);
    leftScan = results[0];
    rightScan = results[1];
  }

  final caseInsensitive = leftFs.style == PathStyle.windows || rightFs.style == PathStyle.windows;
  final excludedCount = leftScan.excludedCount + rightScan.excludedCount;
  final skippedLinks = leftScan.skippedLinks + rightScan.skippedLinks;
  final plan = planFolderSync(
    left: leftScan.nodes,
    right: rightScan.nodes,
    mode: mode,
    compare: compare,
    caseInsensitive: caseInsensitive,
    leftSkipped: leftScan.skipped,
    rightSkipped: rightScan.skipped,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
  );
  return SyncComparison(
    leftRoot: leftScan.resolvedRoot,
    rightRoot: rightScan.resolvedRoot,
    leftNodes: leftScan.nodes,
    rightNodes: rightScan.nodes,
    leftSkipped: leftScan.skipped,
    rightSkipped: rightScan.skipped,
    caseInsensitive: caseInsensitive,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
    plan: plan,
  );
}

/// Executes every actionable item in [plan] against two open [FileSystem] roots using atomic `.part` staging.
/// Deletions run last, so a renamed file arrives under its new name before the old one goes.
Future<SyncRunResult> executeSyncFileSystems({
  required FileSystem leftFs,
  required String leftRoot,
  required FileSystem rightFs,
  required String rightRoot,
  required SyncPlan plan,
  CancellationToken? cancel,
  void Function()? checkCurrent,
  void Function(SyncRunProgress progress)? onProgress,
}) async {
  void check() {
    if (cancel?.isCancelled ?? false) throw const OpFailure('cancelled');
    checkCurrent?.call();
  }

  final todo = [
    for (final item in plan.items)
      if (item.action != SyncAction.skip && item.action != SyncAction.delete) item,
    for (final item in plan.items)
      if (item.action == SyncAction.delete) item,
  ];
  final totalItems = todo.length;
  final totalBytes = todo.fold<int>(0, (sum, item) => sum + item.transferBytes);
  final ensuredLeft = <String>{};
  final ensuredRight = <String>{};

  var completedItems = 0;
  var completedBytes = 0;
  var copiedToRight = 0;
  var copiedToLeft = 0;
  var createdDirs = 0;
  var deleted = 0;
  var bytesTransferred = 0;
  var cancelled = false;
  final failures = <SyncItemFailure>[];

  Future<void> ensureDir(FileSystem fs, String root, List<String> segments, Set<String> cache) async {
    var current = root;
    final prefix = <String>[];
    for (final seg in segments) {
      if (!validCopyName(seg, fs.style)) throw const OpFailure('invalidName');
      prefix.add(seg);
      final key = prefix.join('/');
      current = fs.style.join(current, seg);
      if (cache.contains(key)) continue;
      check();
      final existing = await fs.stat(current);
      check();
      if (existing == null) {
        await fs.mkdir(current);
      } else if (!existing.isDir) {
        throw const OpFailure('conflict');
      }
      cache.add(key);
    }
  }

  String joinSegments(PathStyle style, String root, List<String> segments) => segments.fold(root, style.join);

  final emptied = <bool, Map<String, List<String>>>{true: {}, false: {}};

  Future<void> deleteItem(SyncItem item) async {
    final onLeft = item.kind == SyncDiffKind.leftOnly;
    final fs = onLeft ? leftFs : rightFs, other = onLeft ? rightFs : leftFs;
    final path = joinSegments(fs.style, onLeft ? leftRoot : rightRoot, item.segments);
    if (!item.canDelete) throw const OpFailure('unsupportedType');
    final now = await fs.stat(path);
    check();
    if (now != null) {
      final expected = (onLeft ? item.left : item.right)!;
      // A directory's own time moves whenever something in it does; rmdir refuses it if it is no longer empty.
      if (now.kind != expected.kind || (!now.isDir && !now.sameAs(expected))) throw const OpFailure('targetChanged');
      if (await other.stat(joinSegments(other.style, onLeft ? rightRoot : leftRoot, item.segments)) != null) {
        throw const OpFailure('targetChanged');
      }
      check();
      await (now.isDir ? fs.rmdir(path) : fs.delete(path));
    }
    for (var n = item.segments.length - 1; n > 0; n--) {
      final parent = item.segments.sublist(0, n);
      emptied[onLeft]![parent.join('/')] = parent;
    }
  }

  /// Removes the folders deletions left empty, deepest first, unless the other side has them too.
  Future<void> removeEmptied(bool onLeft) async {
    final fs = onLeft ? leftFs : rightFs, other = onLeft ? rightFs : leftFs;
    final dirs = emptied[onLeft]!.values.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final segments in dirs) {
      if (cancel?.isCancelled ?? false) return;
      try {
        checkCurrent?.call();
        if (await other.stat(joinSegments(other.style, onLeft ? rightRoot : leftRoot, segments)) != null) continue;
        await fs.rmdir(joinSegments(fs.style, onLeft ? leftRoot : rightRoot, segments));
      } on FsError catch (e) {
        if (e.kind == FsFailure.lost) return;
        // Still holds something; it stays.
      }
    }
  }

  for (final item in todo) {
    if (cancel?.isCancelled ?? false) {
      cancelled = true;
      break;
    }
    final toRight = item.action == SyncAction.copyToRight;
    final srcFs = toRight ? leftFs : rightFs;
    final dstFs = toRight ? rightFs : leftFs;
    final srcRoot = toRight ? leftRoot : rightRoot;
    final dstRoot = toRight ? rightRoot : leftRoot;
    final dstCache = toRight ? ensuredRight : ensuredLeft;
    final expectedDst = toRight ? item.right : item.left;

    onProgress?.call(
      SyncRunProgress(
        completedItems: completedItems,
        totalItems: totalItems,
        completedBytes: completedBytes,
        totalBytes: totalBytes,
        currentPath: item.relPath,
        currentAction: item.action,
        failedCount: failures.length,
      ),
    );

    try {
      check();
      if (item.action != SyncAction.delete) {
        for (final seg in item.segments) {
          if (!validCopyName(seg, dstFs.style)) throw const OpFailure('invalidName');
        }
      }
      if (item.action == SyncAction.delete) {
        await deleteItem(item);
        deleted++;
      } else if (item.isDirectory) {
        await ensureDir(dstFs, dstRoot, item.segments, dstCache);
        createdDirs++;
      } else {
        final srcPath = joinSegments(srcFs.style, srcRoot, item.segments);
        final dstPath = joinSegments(dstFs.style, dstRoot, item.segments);
        final srcNow = await srcFs.stat(srcPath);
        check();
        if (srcNow == null) throw const OpFailure('sourceMissing');
        if (srcNow.kind != FileKind.file) throw const OpFailure('unsupportedType');

        if (item.segments.length > 1) {
          await ensureDir(dstFs, dstRoot, item.segments.sublist(0, item.segments.length - 1), dstCache);
        }

        final dstNow = await dstFs.stat(dstPath);
        check();
        FileEntry? replacing;
        if (dstNow != null) {
          if (dstNow.isDir) throw const OpFailure('conflict');
          if (expectedDst == null || !dstNow.sameAs(expectedDst)) {
            throw const OpFailure('targetChanged');
          }
          if (!dstFs.canReplace) throw const OpFailure('replaceUnsupported');
          replacing = dstNow;
        }

        final baseBytes = completedBytes;
        final written = await writeVerified(
          dstFs,
          dstPath,
          srcFs.read(srcPath),
          expectedSize: srcNow.size,
          replacing: replacing,
          onProgress: (n) => onProgress?.call(
            SyncRunProgress(
              completedItems: completedItems,
              totalItems: totalItems,
              completedBytes: baseBytes + n,
              totalBytes: totalBytes,
              currentPath: item.relPath,
              currentAction: item.action,
              failedCount: failures.length,
            ),
          ),
          cancel: cancel,
          checkCurrent: check,
        );
        if (cancel?.isCancelled ?? false) {
          cancelled = true;
          break;
        }
        if (srcNow.modified != null && dstFs is ModifiableFileTime) {
          await (dstFs as ModifiableFileTime)
              .setModified(dstPath, srcNow.modified!)
              .then((_) {}, onError: (Object _) {});
        }
        bytesTransferred += written;
        completedBytes = baseBytes + written;
        if (toRight) {
          copiedToRight++;
        } else {
          copiedToLeft++;
        }
      }
      completedItems++;
    } on OpFailure catch (e) {
      if (e.code == 'cancelled' || (cancel?.isCancelled ?? false)) {
        cancelled = true;
        break;
      }
      failures.add(SyncItemFailure(relPath: item.relPath, code: e.code, detail: e.detail));
      completedItems++;
    } on FsError catch (e) {
      if (cancel?.isCancelled ?? false) {
        cancelled = true;
        break;
      }
      failures.add(SyncItemFailure(relPath: item.relPath, code: e.kind.name, detail: e.detail));
      completedItems++;
      if (e.kind == FsFailure.lost) break;
    } on Object catch (e) {
      if (cancel?.isCancelled ?? false) {
        cancelled = true;
        break;
      }
      failures.add(SyncItemFailure(relPath: item.relPath, code: 'failed', detail: '$e'));
      completedItems++;
    }
  }

  if (!cancelled) {
    await removeEmptied(true);
    await removeEmptied(false);
  }

  onProgress?.call(
    SyncRunProgress(
      completedItems: completedItems,
      totalItems: totalItems,
      completedBytes: completedBytes,
      totalBytes: totalBytes,
      currentPath: '',
      currentAction: SyncAction.skip,
      failedCount: failures.length,
    ),
  );

  return SyncRunResult(
    copiedToRight: copiedToRight,
    copiedToLeft: copiedToLeft,
    createdDirs: createdDirs,
    deleted: deleted,
    bytesTransferred: bytesTransferred,
    failures: List.unmodifiable(failures),
    cancelled: cancelled,
  );
}

final folderSyncServiceProvider = Provider<FolderSyncService>(
  (ref) => FolderSyncService(ref.read(fileSystemsProvider)),
);

/// Coordinates folder sync over [FileSystems], going through [HostTrustService] and the shared SSH pool.
class FolderSyncService {
  const FolderSyncService(this._pool);

  final FileSystems _pool;

  Future<SyncComparison> compare({
    required SyncEndpoint left,
    required SyncEndpoint right,
    Host? leftHost,
    Host? rightHost,
    required SyncMode mode,
    required SyncCompareBy compare,
    required SyncExclusions exclusions,
    required ConnectPrompts prompts,
    CancellationToken? cancel,
    void Function(SyncScanProgress progress)? onProgress,
  }) async {
    for (final host in [?leftHost, ?rightHost]) {
      _pool.remember(host);
    }
    FsHandle? leftHandle;
    FsHandle? rightHandle;
    try {
      leftHandle = await _pool.acquire(left.hostId, prompts, cancel: cancel);
      rightHandle = await _pool.acquire(right.hostId, prompts, cancel: cancel);
      return await compareSyncFileSystems(
        leftFs: leftHandle.fs,
        leftPath: left.path,
        rightFs: rightHandle.fs,
        rightPath: right.path,
        sameMachine: left.hostId == right.hostId,
        mode: mode,
        compare: compare,
        exclusions: exclusions,
        cancel: cancel,
        checkCurrent: () {
          if (!leftHandle!.isCurrent || !rightHandle!.isCurrent) throw const FsError(FsFailure.lost);
        },
        onProgress: onProgress,
      );
    } finally {
      leftHandle?.release();
      rightHandle?.release();
    }
  }

  Future<SyncRunResult> execute({
    required SyncEndpoint left,
    required String leftRoot,
    required SyncEndpoint right,
    required String rightRoot,
    Host? leftHost,
    Host? rightHost,
    required SyncPlan plan,
    required ConnectPrompts prompts,
    CancellationToken? cancel,
    void Function(SyncRunProgress progress)? onProgress,
  }) async {
    for (final host in [?leftHost, ?rightHost]) {
      _pool.remember(host);
    }
    FsHandle? leftHandle;
    FsHandle? rightHandle;
    try {
      leftHandle = await _pool.acquire(left.hostId, prompts, cancel: cancel);
      rightHandle = await _pool.acquire(right.hostId, prompts, cancel: cancel);
      return await executeSyncFileSystems(
        leftFs: leftHandle.fs,
        leftRoot: leftRoot,
        rightFs: rightHandle.fs,
        rightRoot: rightRoot,
        plan: plan,
        cancel: cancel,
        checkCurrent: () {
          if (!leftHandle!.isCurrent || !rightHandle!.isCurrent) throw const FsError(FsFailure.lost);
        },
        onProgress: onProgress,
      );
    } finally {
      leftHandle?.release();
      rightHandle?.release();
    }
  }
}
