import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/presentation/directory_tree.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _FakeFs implements FileSystem {
  _FakeFs({this.style = PathStyle.posix, Map<String, List<FileEntry>>? dirs, Set<String>? existingPaths})
    : dirs = dirs ?? {},
      existingPaths = existingPaths ?? {};

  @override
  final PathStyle style;

  final Map<String, List<FileEntry>> dirs;
  final Set<String> existingPaths;
  final List<(String from, String to)> renames = [];

  @override
  bool get canChmod => false;

  @override
  bool get canReplace => false;

  @override
  Future<String> home() async => style == PathStyle.windows ? r'C:\' : '/';

  @override
  Future<String> resolve(String path) async => path;

  @override
  Future<List<FileEntry>> list(String dir) async => dirs[dir] ?? const [];

  @override
  Future<FileEntry?> stat(String path) async => null;

  @override
  Future<void> mkdir(String path) => throw UnimplementedError();

  @override
  Future<void> rename(String from, String to, {void Function()? checkCurrent}) async {
    if (existingPaths.contains(to)) throw const FsError(FsFailure.exists);
    renames.add((from, to));
  }

  @override
  Future<void> replace(String from, String to, {void Function()? checkCurrent}) => throw UnimplementedError();

  @override
  Future<void> delete(String path) => throw UnimplementedError();

  @override
  Future<void> rmdir(String path) => throw UnimplementedError();

  @override
  Future<void> chmod(String path, int mode) => throw UnimplementedError();

  @override
  Stream<Uint8List> read(String path, {int offset = 0}) => const Stream.empty();

  @override
  Future<int> create(
    String path,
    Stream<Uint8List> data, {
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => throw UnimplementedError();

  @override
  Future<int> append(
    String path,
    Stream<Uint8List> data, {
    required int offset,
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => throw UnimplementedError();

  @override
  Future<void> close() async {}
}

void main() {
  test('canMoveEntriesTo validates same dir, self, descendant, and Windows case-insensitivity', () {
    final dir = Directory.systemTemp.createTempSync('sshairy-move-check-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(scope.dispose);

    final posixBrowser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = _FakeFs(style: PathStyle.posix)
      ..status = BrowserStatus.ready
      ..path = '/work';
    addTearDown(posixBrowser.dispose);

    const file = FileEntry('a.txt', FileKind.file);
    const sub = FileEntry('sub', FileKind.directory);
    expect(canMoveEntriesTo(posixBrowser, const [file], '/work/sub'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file], '/other'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file], '/work'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub/nested'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub2'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file, sub], '/work/sub/nested'), isFalse);

    final winBrowser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = _FakeFs(style: PathStyle.windows)
      ..status = BrowserStatus.ready
      ..path = r'C:\Work';
    addTearDown(winBrowser.dispose);

    expect(canMoveEntriesTo(winBrowser, const [sub], r'c:\work\sub\nested'), isFalse);
    expect(canMoveEntriesTo(winBrowser, const [sub], r'c:\work\other'), isTrue);
  });

  test('FileBrowser.moveTo renames entries, drops moved names from selection, and reports conflicts', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-move-op-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(scope.dispose);

    final fs = _FakeFs(
      dirs: {
        '/work': const [
          FileEntry('a.txt', FileKind.file),
          FileEntry('b.txt', FileKind.file),
          FileEntry('c.txt', FileKind.file),
          FileEntry('keep.txt', FileKind.file),
        ],
      },
      existingPaths: {'/work/sub/c.txt'},
    );
    final browser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = fs
      ..status = BrowserStatus.ready
      ..path = '/work'
      ..selected = {'a.txt', 'b.txt', 'keep.txt'};
    addTearDown(browser.dispose);

    final failure = await browser.moveTo(
      const [FileEntry('a.txt', FileKind.file), FileEntry('b.txt', FileKind.file)],
      '/work/sub',
    );
    expect(failure, isNull);
    expect(fs.renames, [('/work/a.txt', '/work/sub/a.txt'), ('/work/b.txt', '/work/sub/b.txt')]);
    expect(browser.selected, {'keep.txt'});

    final conflict = await browser.moveTo(const [FileEntry('c.txt', FileKind.file)], '/work/sub');
    expect(conflict, isA<FsError>().having((e) => e.kind, 'kind', FsFailure.exists));
  });

  testWidgets('DirectoryTree accepts FileDrag and moves entries into the dropped folder', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-tree-drop-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(scope.dispose);

    final fs = _FakeFs(
      dirs: {
        '/': const [FileEntry('dest', FileKind.directory), FileEntry('work', FileKind.directory)],
        '/work': const [FileEntry('notes.txt', FileKind.file)],
      },
    );
    final browser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = fs
      ..status = BrowserStatus.ready
      ..path = '/work'
      ..entries = const [FileEntry('notes.txt', FileKind.file)];
    addTearDown(browser.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light, Accent.blue, 14, null, null),
          home: Scaffold(
            body: Column(
              children: [
                Draggable<FileDrag>(
                  data: FileDrag(browser, const [FileEntry('notes.txt', FileKind.file)]),
                  feedback: const Material(child: Text('drag')),
                  child: const SizedBox(width: 100, height: 32, child: Center(child: Text('SRC'))),
                ),
                Expanded(child: DirectoryTree(browser: browser)),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final src = tester.getCenter(find.text('SRC'));
    final dst = tester.getCenter(find.text('dest'));
    final gesture = await tester.startGesture(src);
    await tester.pump();
    await gesture.moveTo(dst);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(fs.renames, [('/work/notes.txt', '/dest/notes.txt')]);
  });
}
