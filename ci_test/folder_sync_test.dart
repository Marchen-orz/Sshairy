import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/files/adapters/local_fs.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_ops.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/application/folder_sync.dart';
import 'package:sshairy/features/files/domain/folder_sync.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/files/presentation/files_page.dart';
import 'package:sshairy/features/files/presentation/folder_sync_panel.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _RecordingFs implements FileSystem, ModifiableFileTime {
  _RecordingFs(this._inner);

  final LocalFileSystem _inner;
  final listedDirs = <String>[];

  @override
  PathStyle get style => _inner.style;
  @override
  Future<String> home() => _inner.home();
  @override
  Future<String> resolve(String path) => _inner.resolve(path);
  @override
  Future<List<FileEntry>> list(String dir) {
    listedDirs.add(dir);
    return _inner.list(dir);
  }

  @override
  Future<FileEntry?> stat(String path) => _inner.stat(path);
  @override
  Future<void> mkdir(String path) => _inner.mkdir(path);
  @override
  Future<void> rename(String from, String to, {void Function()? checkCurrent}) =>
      _inner.rename(from, to, checkCurrent: checkCurrent);
  @override
  bool get canReplace => _inner.canReplace;
  @override
  Future<void> replace(String from, String to, {void Function()? checkCurrent}) =>
      _inner.replace(from, to, checkCurrent: checkCurrent);
  @override
  Future<void> delete(String path) => _inner.delete(path);
  @override
  Future<void> rmdir(String path) => _inner.rmdir(path);
  @override
  bool get canChmod => _inner.canChmod;
  @override
  Future<void> chmod(String path, int mode) => _inner.chmod(path, mode);
  @override
  Stream<Uint8List> read(String path, {int offset = 0}) => _inner.read(path, offset: offset);
  @override
  Future<int> create(
    String path,
    Stream<Uint8List> data, {
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => _inner.create(path, data, onProgress: onProgress, cancel: cancel, checkCurrent: checkCurrent);
  @override
  Future<int> append(
    String path,
    Stream<Uint8List> data, {
    required int offset,
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => _inner.append(path, data, offset: offset, onProgress: onProgress, cancel: cancel, checkCurrent: checkCurrent);
  @override
  Future<void> close() => _inner.close();
  @override
  Future<void> setModified(String path, DateTime time) => _inner.setModified(path, time);
}

void _writeFile(Directory root, String rel, String content, {DateTime? modified}) {
  final sep = Platform.pathSeparator;
  final file = File('${root.path}$sep${rel.replaceAll('/', sep)}');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
  if (modified != null) file.setLastModifiedSync(modified);
}

String _readFile(Directory root, String rel) {
  final sep = Platform.pathSeparator;
  return File('${root.path}$sep${rel.replaceAll('/', sep)}').readAsStringSync();
}

bool _existsFile(Directory root, String rel) {
  final sep = Platform.pathSeparator;
  return File('${root.path}$sep${rel.replaceAll('/', sep)}').existsSync();
}

bool _existsDir(Directory root, String rel) {
  final sep = Platform.pathSeparator;
  return Directory('${root.path}$sep${rel.replaceAll('/', sep)}').existsSync();
}

SyncNode _fileNode(String rel, int size, DateTime modified) {
  final segs = rel.split('/');
  return SyncNode(
    relPath: rel,
    segments: segs,
    entry: FileEntry(segs.last, FileKind.file, size: size, modified: modified),
  );
}

SyncNode _dirNode(String rel) {
  final segs = rel.split('/');
  return SyncNode(relPath: rel, segments: segs, entry: FileEntry(segs.last, FileKind.directory));
}

void main() {
  test('SyncExclusions matches built-in folders, custom folders, and file types', () {
    final defaults = SyncExclusions.defaults;
    expect(defaults.matchesDirectory('.git', '.git'), isTrue);
    expect(defaults.matchesDirectory('node_modules', 'web/node_modules'), isTrue);
    expect(defaults.matchesDirectory('dist', 'dist'), isFalse, reason: 'build outputs default off');

    final custom = defaults
        .toggleBuiltin('dist')
        .addCustomFolders(SyncExclusions.splitInput('/logs/, data/raw, *.egg-info, ../bad'))
        .addFileTypes(SyncExclusions.splitInput('log, .pyc, *.tmp, .DS_Store, Thumbs.db'));

    expect(custom.matchesDirectory('dist', 'dist'), isTrue);
    expect(custom.matchesDirectory('logs', 'logs'), isTrue);
    expect(custom.matchesDirectory('raw', 'data/raw'), isTrue);
    expect(custom.matchesDirectory('raw', 'other/raw'), isFalse);
    expect(custom.matchesDirectory('pkg.egg-info', 'pkg.egg-info'), isTrue);
    expect(custom.customFolders.contains('../bad'), isFalse);

    expect(custom.matchesFile('app.log'), isTrue);
    expect(custom.matchesFile('catalog'), isFalse);
    expect(custom.matchesFile('main.pyc'), isTrue);
    expect(custom.matchesFile('cache.TMP'), isTrue);
    expect(custom.matchesFile('.DS_Store'), isTrue);
    expect(custom.matchesFile('Thumbs.db'), isTrue);
    expect(custom.matchesFile('main.dart'), isFalse);

    final roundTrip = SyncExclusions.fromJson(custom.toJson());
    expect(roundTrip, custom);
  });

  test('planFolderSync plans two-way, one-way, conflicts, type mismatches and case clashes', () {
    final t0 = DateTime.utc(2026, 12, 1, 10, 0, 0);
    final t1 = t0.add(const Duration(seconds: 1)); // within 2s tolerance
    final t2 = t0.add(const Duration(seconds: 10)); // newer

    final left = {
      'only_left.txt': _fileNode('only_left.txt', 10, t0),
      'same.txt': _fileNode('same.txt', 20, t0),
      'left_newer.txt': _fileNode('left_newer.txt', 30, t2),
      'right_newer.txt': _fileNode('right_newer.txt', 30, t0),
      'conflict.txt': _fileNode('conflict.txt', 15, t0),
      'type_clash': _dirNode('type_clash'),
      'type_clash/child.txt': _fileNode('type_clash/child.txt', 5, t0),
      'Readme.md': _fileNode('Readme.md', 8, t0),
      'empty_left': _dirNode('empty_left'),
    };
    final right = {
      'only_right.txt': _fileNode('only_right.txt', 12, t0),
      'same.txt': _fileNode('same.txt', 20, t1),
      'left_newer.txt': _fileNode('left_newer.txt', 25, t0),
      'right_newer.txt': _fileNode('right_newer.txt', 35, t2),
      'conflict.txt': _fileNode('conflict.txt', 99, t1),
      'type_clash': _fileNode('type_clash', 4, t0),
      'readme.md': _fileNode('readme.md', 8, t0),
    };

    final twoWay = planFolderSync(
      left: left,
      right: right,
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      caseInsensitive: true,
    );
    expect(twoWay.unchangedFiles, 1);
    SyncItem byPath(SyncPlan p, String rel) => p.items.firstWhere((i) => i.relPath == rel);

    expect(byPath(twoWay, 'only_left.txt').action, SyncAction.copyToRight);
    expect(byPath(twoWay, 'only_right.txt').action, SyncAction.copyToLeft);
    expect(byPath(twoWay, 'left_newer.txt').action, SyncAction.copyToRight);
    expect(byPath(twoWay, 'right_newer.txt').action, SyncAction.copyToLeft);
    expect(byPath(twoWay, 'empty_left').isDirectory, isTrue);
    expect(byPath(twoWay, 'empty_left').action, SyncAction.copyToRight);

    expect(byPath(twoWay, 'conflict.txt').kind, SyncDiffKind.conflict);
    expect(byPath(twoWay, 'conflict.txt').action, SyncAction.skip);

    expect(byPath(twoWay, 'type_clash').kind, SyncDiffKind.typeConflict);
    expect(byPath(twoWay, 'type_clash').canCopyToRight, isFalse);
    expect(byPath(twoWay, 'type_clash/child.txt').kind, SyncDiffKind.typeConflict);

    expect(byPath(twoWay, 'Readme.md').kind, SyncDiffKind.caseConflict);
    expect(byPath(twoWay, 'readme.md').kind, SyncDiffKind.caseConflict);

    final resolved = twoWay.resolveConflicts(SyncAction.copyToRight);
    expect(byPath(resolved, 'conflict.txt').action, SyncAction.copyToRight);
    expect(byPath(resolved, 'type_clash').action, SyncAction.skip, reason: 'non-resolvable conflict stays skipped');

    final oneWay = planFolderSync(
      left: left,
      right: right,
      mode: SyncMode.leftToRight,
      compare: SyncCompareBy.sizeAndMtime,
      caseInsensitive: true,
    );
    expect(byPath(oneWay, 'only_left.txt').action, SyncAction.copyToRight);
    expect(byPath(oneWay, 'only_right.txt').action, SyncAction.delete);
    expect(byPath(oneWay, 'right_newer.txt').action, SyncAction.skip, reason: 'newer target skipped by default');
    expect(byPath(oneWay, 'conflict.txt').action, SyncAction.copyToRight);
    expect((oneWay.deleteLeftCount, oneWay.deleteRightCount), (0, 1));
    expect(byPath(oneWay, 'conflict.txt').withAction(SyncAction.delete).action, SyncAction.copyToRight);

    // Two-way deletes only where it is asked to.
    expect(twoWay.deleteCount, 0);
    expect(byPath(twoWay, 'only_left.txt').withAction(SyncAction.delete).action, SyncAction.delete);
  });

  test('planFolderSync never deletes around links and excluded entries', () {
    final t0 = DateTime.utc(2026, 12, 1);
    final plan = planFolderSync(
      left: const {},
      right: {
        'extra.txt': _fileNode('extra.txt', 1, t0),
        'keeps': _dirNode('keeps'),
        'linked': _dirNode('linked'),
        'linked/a.txt': _fileNode('linked/a.txt', 1, t0),
      },
      mode: SyncMode.leftToRight,
      compare: SyncCompareBy.sizeAndMtime,
      caseInsensitive: false,
      leftSkipped: {'linked'},
      rightSkipped: {'keeps/node_modules'},
    );
    SyncItem byPath(String rel) => plan.items.firstWhere((i) => i.relPath == rel);
    expect(byPath('extra.txt').action, SyncAction.delete);
    for (final kept in ['keeps', 'linked/a.txt']) {
      expect(byPath(kept).action, SyncAction.skip, reason: kept);
      expect(byPath(kept).canDelete, isFalse, reason: kept);
      expect(byPath(kept).withAction(SyncAction.delete).action, SyncAction.skip, reason: kept);
    }
  });

  test('one-way sync deletes target extras last, with the folders they emptied', () async {
    final root = Directory.systemTemp.createTempSync('sshairy-folder-sync-delete-');
    addTearDown(() => root.deleteSync(recursive: true));
    final left = Directory('${root.path}${Platform.pathSeparator}left')..createSync();
    final right = Directory('${root.path}${Platform.pathSeparator}right')..createSync();
    final t0 = DateTime(2026, 6, 1, 10);
    _writeFile(left, 'new.txt', 'renamed', modified: t0);
    _writeFile(left, 'shared/keep.txt', 'keep', modified: t0);
    _writeFile(right, 'shared/keep.txt', 'keep', modified: t0);
    _writeFile(right, 'shared/old.txt', 'old', modified: t0);
    _writeFile(right, 'gone/deep/a.txt', 'a', modified: t0);
    _writeFile(right, 'gone/b.txt', 'b', modified: t0);
    _writeFile(right, 'app/c.txt', 'c', modified: t0);
    _writeFile(right, 'app/node_modules/x.js', 'x', modified: t0);
    _writeFile(right, 'edited.txt', 'before', modified: t0);
    _writeFile(right, 'arrived.txt', 'r', modified: t0);
    Directory('${right.path}${Platform.pathSeparator}empty').createSync();

    final compared = await compareSyncFileSystems(
      leftFs: localFiles,
      leftPath: left.path,
      rightFs: localFiles,
      rightPath: right.path,
      sameMachine: true,
      mode: SyncMode.leftToRight,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: SyncExclusions.defaults,
    );
    expect(compared.plan.copyCount, 1);
    expect(compared.plan.deleteRightCount, 7);

    // Changed after the comparison, or present on the source by now: neither may go.
    _writeFile(right, 'edited.txt', 'after the comparison', modified: DateTime(2026, 6, 2));
    _writeFile(left, 'arrived.txt', 'l', modified: t0);

    final order = <String>[];
    final run = await executeSyncFileSystems(
      leftFs: localFiles,
      leftRoot: compared.leftRoot,
      rightFs: localFiles,
      rightRoot: compared.rightRoot,
      plan: compared.plan,
      onProgress: (p) {
        if (p.currentPath.isNotEmpty && !order.contains(p.currentPath)) order.add(p.currentPath);
      },
    );
    expect(order.first, 'new.txt');
    expect(run.deleted, 5);
    expect(
      {for (final f in run.failures) f.relPath: f.code},
      {'edited.txt': 'targetChanged', 'arrived.txt': 'targetChanged'},
    );
    expect(_readFile(right, 'new.txt'), 'renamed');
    expect(_readFile(right, 'shared/keep.txt'), 'keep');
    expect(_existsFile(right, 'shared/old.txt'), isFalse);
    expect(_existsDir(right, 'gone'), isFalse);
    expect(_existsDir(right, 'empty'), isFalse);
    expect(_existsFile(right, 'app/c.txt'), isFalse);
    expect(_readFile(right, 'app/node_modules/x.js'), 'x', reason: 'excluded content stays');
    expect(_readFile(right, 'edited.txt'), 'after the comparison');
    expect(_readFile(right, 'arrived.txt'), 'r');
    expect(_existsFile(left, 'new.txt'), isTrue);
  });

  test('scanSyncTree prunes excluded folders before descending and executes full two-way sync', () async {
    final root = Directory.systemTemp.createTempSync('sshairy-folder-sync-');
    addTearDown(() => root.deleteSync(recursive: true));
    final leftDir = Directory('${root.path}${Platform.pathSeparator}left')..createSync();
    final rightDir = Directory('${root.path}${Platform.pathSeparator}right')..createSync();

    final oldTime = DateTime(2026, 6, 1, 12, 0, 0);
    final newTime = DateTime(2026, 6, 2, 12, 0, 0);

    _writeFile(leftDir, 'only_left.txt', 'from-left', modified: oldTime);
    _writeFile(leftDir, 'updated.txt', 'newer-left-content', modified: newTime);
    _writeFile(leftDir, 'same.txt', 'identical', modified: oldTime);
    _writeFile(leftDir, 'conflict.txt', 'left-conflict', modified: oldTime);
    _writeFile(leftDir, 'node_modules/pkg/index.js', 'ignored-dir', modified: oldTime);
    _writeFile(leftDir, 'logs/server.log', 'ignored-custom-dir', modified: oldTime);
    _writeFile(leftDir, 'debug.log', 'ignored-file-type', modified: oldTime);
    Directory('${leftDir.path}${Platform.pathSeparator}empty_left').createSync();

    _writeFile(rightDir, 'sub/only_right.txt', 'from-right', modified: oldTime);
    _writeFile(rightDir, 'updated.txt', 'old', modified: oldTime);
    _writeFile(rightDir, 'same.txt', 'identical', modified: oldTime);
    _writeFile(rightDir, 'conflict.txt', 'right-conflict-longer', modified: oldTime);

    final exclusions = SyncExclusions.defaults.addCustomFolders(['logs']).addFileTypes(['.log']);
    final leftFs = _RecordingFs(localFiles);
    final rightFs = _RecordingFs(localFiles);

    final compared = await compareSyncFileSystems(
      leftFs: leftFs,
      leftPath: leftDir.path,
      rightFs: rightFs,
      rightPath: rightDir.path,
      sameMachine: true,
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: exclusions,
    );

    // Excluded directories must be pruned before listing their children.
    expect(leftFs.listedDirs.any((d) => d.contains('node_modules') || d.contains('logs')), isFalse);
    expect(compared.plan.excludedCount, 3, reason: 'node_modules, logs, and debug.log excluded');
    expect(compared.plan.unchangedFiles, 1);
    expect(compared.plan.conflictCount, 1);

    final resolvedPlan = compared.plan.resolveConflicts(SyncAction.copyToRight);
    final run = await executeSyncFileSystems(
      leftFs: leftFs,
      leftRoot: compared.leftRoot,
      rightFs: rightFs,
      rightRoot: compared.rightRoot,
      plan: resolvedPlan,
    );

    expect(run.cancelled, isFalse);
    expect(run.failures, isEmpty);
    expect(_readFile(rightDir, 'only_left.txt'), 'from-left');
    expect(_readFile(rightDir, 'updated.txt'), 'newer-left-content');
    expect(_readFile(rightDir, 'conflict.txt'), 'left-conflict');
    expect(_existsDir(rightDir, 'empty_left'), isTrue);
    expect(_readFile(leftDir, 'sub/only_right.txt'), 'from-right');
    expect(_existsFile(rightDir, 'node_modules/pkg/index.js'), isFalse);
    expect(_existsFile(rightDir, 'logs/server.log'), isFalse);
    expect(_existsFile(rightDir, 'debug.log'), isFalse);

    // Re-comparing immediately after sync should find both folders up to date thanks to mtime preservation.
    final after = await compareSyncFileSystems(
      leftFs: localFiles,
      leftPath: leftDir.path,
      rightFs: localFiles,
      rightPath: rightDir.path,
      sameMachine: true,
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: exclusions,
    );
    expect(after.plan.items, isEmpty);
  });

  test('compareSyncFileSystems rejects same or nested directories and execute detects targetChanged', () async {
    final root = Directory.systemTemp.createTempSync('sshairy-folder-sync-guard-');
    addTearDown(() => root.deleteSync(recursive: true));
    final sub = Directory('${root.path}${Platform.pathSeparator}sub')..createSync();

    await expectLater(
      compareSyncFileSystems(
        leftFs: localFiles,
        leftPath: root.path,
        rightFs: localFiles,
        rightPath: sub.path,
        sameMachine: true,
        mode: SyncMode.twoWay,
        compare: SyncCompareBy.sizeAndMtime,
        exclusions: SyncExclusions.defaults,
      ),
      throwsA(isA<OpFailure>().having((e) => e.code, 'code', 'sameOrNestedFolder')),
    );

    final a = Directory('${root.path}${Platform.pathSeparator}a')..createSync();
    final b = Directory('${root.path}${Platform.pathSeparator}b')..createSync();
    final t0 = DateTime(2026, 6, 1, 10, 0, 0);
    final t1 = DateTime(2026, 6, 2, 10, 0, 0);
    _writeFile(a, 'doc.txt', 'from-a', modified: t1);
    _writeFile(b, 'doc.txt', 'old-b', modified: t0);

    final compared = await compareSyncFileSystems(
      leftFs: localFiles,
      leftPath: a.path,
      rightFs: localFiles,
      rightPath: b.path,
      sameMachine: true,
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: SyncExclusions.defaults,
    );

    // Modify target concurrently after compare to trigger TOCTOU baseline protection.
    _writeFile(b, 'doc.txt', 'concurrent-edit-on-b', modified: DateTime(2026, 6, 3, 10, 0, 0));

    final run = await executeSyncFileSystems(
      leftFs: localFiles,
      leftRoot: compared.leftRoot,
      rightFs: localFiles,
      rightRoot: compared.rightRoot,
      plan: compared.plan,
    );
    expect(run.failures.single.code, 'targetChanged');
    expect(_readFile(b, 'doc.txt'), 'concurrent-edit-on-b', reason: 'must not clobber concurrent target edit');
  });

  test('FolderSyncStore persists favorites, finds exact or swapped pairs, and deletes cleanly', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-sync-store-');
    addTearDown(() => dir.deleteSync(recursive: true));

    final c1 = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    final store = c1.read(folderSyncsProvider.notifier);
    final profile = FolderSyncProfile(
      id: 'p1',
      name: 'App deploy',
      left: const SyncEndpoint(path: r'C:\Work\app'),
      right: const SyncEndpoint(hostId: HostId('srv-1'), path: '/srv/app', label: 'prod'),
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: SyncExclusions.defaults.addCustomFolders(['tmp']).addFileTypes(['.log']),
    );
    expect(await store.save(profile), isTrue);
    await store.markSynced('p1', DateTime.utc(2026, 12, 29, 8, 0));
    await store.saved;
    c1.dispose();

    final c2 = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(c2.dispose);
    final reloaded = c2.read(folderSyncsProvider);
    expect(reloaded, hasLength(1));
    expect(reloaded.single.name, 'App deploy');
    expect(reloaded.single.exclusions.customFolders, ['tmp']);
    expect(reloaded.single.exclusions.fileTypes, ['.log']);
    expect(reloaded.single.lastSyncedAt, DateTime.utc(2026, 12, 29, 8, 0));

    final n2 = c2.read(folderSyncsProvider.notifier);
    expect(n2.findForEndpoints(profile.left, profile.right)?.id, 'p1');
    expect(n2.findForEndpoints(profile.right, profile.left)?.id, 'p1');

    await n2.delete('p1');
    await n2.saved;
    expect(c2.read(folderSyncsProvider), isEmpty);
  });

  test('server-to-server two-way sync streams across separate file systems and cancels sibling on error', () async {
    final root = Directory.systemTemp.createTempSync('sshairy-s2s-sync-');
    addTearDown(() => root.deleteSync(recursive: true));
    final srvA = Directory('${root.path}${Platform.pathSeparator}srvA')..createSync();
    final srvB = Directory('${root.path}${Platform.pathSeparator}srvB')..createSync();

    final t0 = DateTime(2026, 7, 1, 9, 0, 0);
    final t1 = DateTime(2026, 7, 2, 9, 0, 0);
    _writeFile(srvA, 'app/config.yaml', 'from-srv-a', modified: t1);
    _writeFile(srvA, 'app/only_a.txt', 'alpha', modified: t0);
    _writeFile(srvB, 'app/config.yaml', 'old-b', modified: t0);
    _writeFile(srvB, 'app/only_b.txt', 'beta', modified: t0);

    final srvAApp = Directory('${srvA.path}${Platform.pathSeparator}app')..createSync();
    final srvBApp = Directory('${srvB.path}${Platform.pathSeparator}app')..createSync();
    final missingPath = '${srvB.path}${Platform.pathSeparator}missing';

    // Separate servers scan in parallel (sameMachine: false) and stream directly between both FileSystems.
    final compared = await compareSyncFileSystems(
      leftFs: localFiles,
      leftPath: srvAApp.path,
      rightFs: localFiles,
      rightPath: srvBApp.path,
      sameMachine: false,
      mode: SyncMode.twoWay,
      compare: SyncCompareBy.sizeAndMtime,
      exclusions: SyncExclusions.defaults,
    );
    expect(compared.plan.toRightCount, 2);
    expect(compared.plan.toLeftCount, 1);

    final run = await executeSyncFileSystems(
      leftFs: localFiles,
      leftRoot: compared.leftRoot,
      rightFs: localFiles,
      rightRoot: compared.rightRoot,
      plan: compared.plan,
    );
    expect(run.failures, isEmpty);
    expect(run.copiedToRight, 2);
    expect(run.copiedToLeft, 1);
    expect(_readFile(srvB, 'app/config.yaml'), 'from-srv-a');
    expect(_readFile(srvB, 'app/only_a.txt'), 'alpha');
    expect(_readFile(srvA, 'app/only_b.txt'), 'beta');

    // Missing directory on one server fails fast instead of hanging.
    await expectLater(
      compareSyncFileSystems(
        leftFs: localFiles,
        leftPath: srvAApp.path,
        rightFs: localFiles,
        rightPath: missingPath,
        sameMachine: false,
        mode: SyncMode.twoWay,
        compare: SyncCompareBy.sizeAndMtime,
        exclusions: SyncExclusions.defaults,
      ),
      throwsA(isA<FsError>().having((e) => e.kind, 'kind', FsFailure.notFound)),
    );
  });

  testWidgets('FolderSyncPanel compares, edits exclusions, saves favorite and runs two-way sync', (tester) async {
    tester.view.physicalSize = const Size(1024, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final root = Directory.systemTemp.createTempSync('sshairy-sync-ui-');
    addTearDown(() => root.delete(recursive: true).then((_) {}, onError: (Object _) {}));
    final dataDir = Directory('${root.path}${Platform.pathSeparator}data')..createSync();
    final leftDir = Directory('${root.path}${Platform.pathSeparator}left')..createSync();
    final rightDir = Directory('${root.path}${Platform.pathSeparator}right')..createSync();

    final t0 = DateTime(2026, 6, 1, 10, 0, 0);
    _writeFile(leftDir, 'keep.txt', 'hello', modified: t0);
    _writeFile(leftDir, 'logs/ignore_me.txt', 'log-data', modified: t0);
    _writeFile(leftDir, 'temp.bak', 'backup-data', modified: t0);
    _writeFile(rightDir, 'from_right.txt', 'world', modified: t0);

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dataDir.path)]);
    addTearDown(container.dispose);

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: FolderSyncPanel(
              left: SyncEndpoint(path: leftDir.path),
              right: SyncEndpoint(path: rightDir.path),
              onClose: () {},
              promptsBuilder: (_) => const NoPrompts(),
            ),
          ),
        ),
      ),
    );
    await until(() => find.text('keep.txt').evaluate().isNotEmpty);

    Finder key(String name) => find.byKey(ValueKey(name));
    final l = AppLocalizations.of(tester.element(find.byType(FolderSyncPanel)));
    // Files sit under their folder; a file on one side leaves the other side blank.
    expect(find.text('from_right.txt'), findsOneWidget);
    expect(find.text('temp.bak'), findsOneWidget);
    expect(find.text('logs'), findsOneWidget);
    expect(find.text('ignore_me.txt'), findsOneWidget);
    expect(tester.getCenter(find.text('keep.txt')).dx, lessThan(512));
    expect(tester.getCenter(find.text('from_right.txt')).dx, greaterThan(512));

    // The toolbar hides one kind of row at a time.
    await tester.tap(key('sync-show-rightOnly'));
    await tester.pumpAndSettle();
    expect(find.text('from_right.txt'), findsNothing);
    await tester.tap(key('sync-show-rightOnly'));
    await tester.pumpAndSettle();

    // Rules apply when the popup closes, without a separate compare.
    await tester.tap(key('sync-exclusions-toggle'));
    await tester.pumpAndSettle();
    await tester.enterText(key('sync-custom-folder-input'), 'logs');
    await tester.tap(key('sync-custom-folder-add'));
    await tester.enterText(key('sync-file-type-input'), 'bak');
    await tester.tap(key('sync-file-type-add'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(1000, 740));
    await until(() => find.text('temp.bak').evaluate().isEmpty && find.text('keep.txt').evaluate().isNotEmpty);
    expect(find.text('ignore_me.txt'), findsNothing);

    // The middle icon steps through what the item allows: copy, delete, skip.
    final action = key('sync-action-keep.txt');
    Finder icon(IconData data) => find.descendant(of: action, matching: find.byIcon(data));
    expect(icon(AppIcons.arrow_forward), findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(icon(AppIcons.close), findsOneWidget);
    expect(find.textContaining('删除 1 项', findRichText: true), findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(icon(AppIcons.remove), findsOneWidget);

    // A selection is changed together from the context menu.
    await tester.tap(find.text('keep.txt'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.tap(find.text('from_right.txt'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await tester.tap(find.text('from_right.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复默认'));
    await tester.pumpAndSettle();
    expect(icon(AppIcons.arrow_forward), findsOneWidget);

    await tester.tap(key('sync-favorites-menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏同步对'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await until(() => container.read(folderSyncsProvider).length == 1);

    // A run compares again by itself and keeps its result in the bottom bar.
    await tester.tap(key('sync-start'));
    await until(() => find.text('目录已一致').evaluate().isNotEmpty);
    await until(() => container.read(folderSyncsProvider).single.lastSyncedAt != null);
    expect(find.textContaining('已完成同步 2 项'), findsOneWidget);
    await tester.tap(key('sync-show-equal'));
    await tester.pumpAndSettle();
    expect(find.text('keep.txt'), findsNWidgets(2));

    expect(_readFile(rightDir, 'keep.txt'), 'hello');
    expect(_readFile(leftDir, 'from_right.txt'), 'world');
    expect(_existsFile(rightDir, 'temp.bak'), isFalse);
    expect(_existsFile(rightDir, 'logs/ignore_me.txt'), isFalse);

    // One way, what only the target has is deleted, once that is confirmed.
    _writeFile(rightDir, 'extra.txt', 'extra', modified: t0);
    await tester.tap(key('sync-mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.folderSyncLeftToRight).last);
    await tester.pumpAndSettle();
    await tester.tap(key('sync-recompare'));
    await until(() => key('sync-action-extra.txt').evaluate().isNotEmpty);
    await tester.tap(key('sync-start'));
    await tester.pumpAndSettle();
    expect(find.text('永久删除右侧 1 项'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(_existsFile(rightDir, 'extra.txt'), isTrue);
    await tester.tap(key('sync-start'));
    await tester.pumpAndSettle();
    await tester.tap(key('sync-confirm-delete'));
    await until(() => key('sync-row-extra.txt').evaluate().isEmpty);
    expect(find.textContaining('已完成同步 1 项'), findsOneWidget);
    expect(_existsFile(rightDir, 'extra.txt'), isFalse);
    expect(_readFile(rightDir, 'keep.txt'), 'hello');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the divider between two panes opens sync with both sides, one pane uses its toolbar', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('sshairy-sync-seam-');
    addTearDown(() => root.delete(recursive: true).then((_) {}, onError: (Object _) {}));
    final dirs = [
      for (final name in ['a', 'b', 'c', 'd']) Directory('${root.path}${Platform.pathSeparator}$name')..createSync(),
    ];
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(root.path)]);
    addTearDown(container.dispose);
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: active,
              builder: (_, on, _) => FilesPage(active: on),
            ),
          ),
        ),
      ),
    );
    Finder key(String name) => find.byKey(ValueKey(name));
    void place() {
      for (final (i, pane) in tester.widgetList<FilePane>(find.byType(FilePane)).indexed) {
        pane.browser
          ..fs = localFiles
          ..status = BrowserStatus.ready
          ..path = dirs[i].path;
      }
    }

    double opacity(String name) =>
        tester.widget<AnimatedOpacity>(find.descendant(of: key(name), matching: find.byType(AnimatedOpacity))).opacity;
    (String?, String?) sides() {
      final panel = tester.widget<FolderSyncPanel>(find.byType(FolderSyncPanel));
      return (panel.left?.path, panel.right?.path);
    }

    Future<void> close() async {
      // Its comparison may still be running, so nothing settles.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(key('sync-close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(FolderSyncPanel), findsOneWidget, reason: 'stays under the panes fading in');
      await tester.pumpAndSettle();
      expect(find.byType(FolderSyncPanel), findsNothing);
    }

    // The panes are filled in before the page becomes active, so it opens nothing itself.
    place();
    active.value = true;
    await tester.pumpAndSettle();
    expect(key('files-folder-sync'), findsNothing);
    expect(opacity('files-divider-top-sync'), 0);

    // A pointer passing over the line shows nothing; resting on it does.
    final line = tester.getRect(key('files-divider-top'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    await mouse.moveTo(Offset(line.center.dx, 100));
    await tester.pump(const Duration(milliseconds: 60));
    await mouse.moveTo(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 400));
    expect(opacity('files-divider-top-sync'), 0);
    await mouse.moveTo(Offset(line.center.dx, 100));
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity('files-divider-top-sync'), 1);

    // Reaching the button keeps it up; dragging from it resizes, clicking it opens the panel.
    await mouse.moveTo(line.center + const Offset(10, 0));
    await tester.pump(const Duration(milliseconds: 500));
    expect(opacity('files-divider-top-sync'), 1);
    await mouse.down(line.center + const Offset(10, 0));
    await mouse.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(opacity('files-divider-top-sync'), 0);
    await mouse.moveBy(const Offset(40, 0));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.getRect(key('files-divider-top')).left, greaterThan(line.left + 20));
    await mouse.moveTo(tester.getCenter(key('files-divider-top')));
    await tester.pump(const Duration(milliseconds: 500));
    await mouse.down(tester.getCenter(key('files-divider-top')));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(sides(), (dirs[0].path, dirs[1].path));
    await mouse.removePointer();
    await close();

    // Across the rows each column has its own pair, the upper pane on the left.
    await tester.tap(key('files-add-pane').first);
    await tester.pumpAndSettle();
    await tester.tap(key('files-add-pane').first);
    await tester.pumpAndSettle();
    place();
    for (final (name, left, right) in [
      ('files-divider-bottom-sync', 2, 3),
      ('files-divider-rows-sync', 0, 2),
      ('files-divider-rows-sync1', 1, 3),
    ]) {
      tester.widget<IconButton>(find.descendant(of: key(name), matching: find.byType(IconButton))).onPressed!();
      await tester.pump(const Duration(milliseconds: 500));
      expect(sides(), (dirs[left].path, dirs[right].path), reason: name);
      await close();
    }

    for (var i = 0; i < 3; i++) {
      await tester.tap(key('files-close-pane').last);
      await tester.pumpAndSettle();
    }
    expect(
      tester.getCenter(key('files-folder-sync')).dx,
      lessThan(tester.getCenter(find.byIcon(AppIcons.more_horiz)).dx),
    );
    await tester.tap(key('files-folder-sync'));
    await tester.pumpAndSettle();
    expect(sides(), (dirs[0].path, null));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
