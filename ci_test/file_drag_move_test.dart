import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/controls.dart' show AppToggleRow;
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/application/open_with.dart';
import 'package:sshairy/features/files/application/transfers.dart';
import 'package:sshairy/features/files/domain/open_with.dart';
import 'package:sshairy/features/files/presentation/directory_tree.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/ids.dart';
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
  final List<String> deletes = [];
  final List<String> chmods = [], looked = [];

  /// Holds every rename and delete while set.
  Completer<void>? gate;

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
  Future<FileEntry?> stat(String path) async {
    looked.add(path);
    return null;
  }

  @override
  Future<void> mkdir(String path) => throw UnimplementedError();

  @override
  Future<void> rename(String from, String to, {void Function()? checkCurrent}) async {
    await gate?.future;
    if (existingPaths.contains(to)) throw const FsError(FsFailure.exists);
    renames.add((from, to));
    final source = dirs[style.parent(from)] ?? const [];
    final moved = source.where((e) => style.join(style.parent(from), e.name) == from).toList();
    dirs[style.parent(from)] = [...source.where((e) => !moved.contains(e))];
    dirs[style.parent(to)] = [...?dirs[style.parent(to)], ...moved];
  }

  @override
  Future<void> replace(String from, String to, {void Function()? checkCurrent}) => throw UnimplementedError();

  @override
  Future<void> delete(String path) async {
    await gate?.future;
    deletes.add(path);
  }

  @override
  Future<void> rmdir(String path) => throw UnimplementedError();

  @override
  Future<void> chmod(String path, int mode) async => chmods.add(path);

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

class _NoPrograms implements EditorLauncher {
  @override
  Future<List<OpenWithApp>> apps(String fileName) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records what would be queued.
class _Queue extends TransferManager {
  final List<(List<String> paths, String targetDir)> queued = [];

  @override
  List<TransferId> enqueue({
    required Host? from,
    required List<String> paths,
    required Host? to,
    required String targetDir,
    (FileLocation, PathStyle)? fromLocation,
    (FileLocation, PathStyle)? toLocation,
    CancellationToken? cancel,
    DateTime? deadline,
    bool Function()? isAuthorized,
    bool unattended = false,
    TransferReview? review,
    List<String> exclude = const [],
  }) {
    queued.add((paths, targetDir));
    return const [];
  }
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
    expect(canMoveEntriesTo(posixBrowser, const [file], '/work/sub', from: '/work'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file], '/other', from: '/work'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file], '/work', from: '/work'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub', from: '/work'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub/nested', from: '/work'), isFalse);
    expect(canMoveEntriesTo(posixBrowser, const [sub], '/work/sub2', from: '/work'), isTrue);
    expect(canMoveEntriesTo(posixBrowser, const [file, sub], '/work/sub/nested', from: '/work'), isFalse);

    final winBrowser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = _FakeFs(style: PathStyle.windows)
      ..status = BrowserStatus.ready
      ..path = r'C:\Work';
    addTearDown(winBrowser.dispose);

    expect(canMoveEntriesTo(winBrowser, const [sub], r'c:\work\sub\nested', from: r'C:\Work'), isFalse);
    expect(canMoveEntriesTo(winBrowser, const [sub], r'c:\work\other', from: r'C:\Work'), isTrue);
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
      from: '/work',
    );
    expect(failure, isNull);
    expect(fs.renames, [('/work/a.txt', '/work/sub/a.txt'), ('/work/b.txt', '/work/sub/b.txt')]);
    expect(browser.selected, {'keep.txt'});

    final conflict = await browser.moveTo(const [FileEntry('c.txt', FileKind.file)], '/work/sub', from: '/work');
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
    expect(find.text('Move "notes.txt" from /work to /dest?'), findsOneWidget);
    expect(fs.renames, isEmpty);
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(fs.renames, [('/work/notes.txt', '/dest/notes.txt')]);
  });

  const index = FileEntry('index.html', FileKind.file), app = FileEntry('app.js', FileKind.file);

  late _Queue queue;

  (ProviderContainer, FileBrowser, _FakeFs) setUpBrowser(Map<String, List<FileEntry>> dirs, String path) {
    final dir = Directory.systemTemp.createTempSync('sshairy-move-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(
      overrides: [
        dataDirProvider.overrideWithValue(dir.path),
        transfersProvider.overrideWith(() => queue = _Queue()),
        editorLauncherProvider.overrideWithValue(_NoPrograms()),
      ],
    );
    addTearDown(scope.dispose);
    final fs = _FakeFs(dirs: dirs);
    final browser = FileBrowser(scope.read(connectionManagerProvider))
      ..fs = fs
      ..status = BrowserStatus.ready
      ..path = path
      ..entries = dirs[path]!;
    addTearDown(browser.dispose);
    return (scope, browser, fs);
  }

  test('a move or delete keeps to its source folder when the pane goes elsewhere meanwhile', () async {
    final (_, browser, fs) = setUpBrowser({
      '/work': const [app, index],
      '/live': const [app, index],
    }, '/work');

    fs.gate = Completer();
    final moving = browser.moveTo(const [app, index], '/dest', from: '/work');
    await browser.go('/live');
    browser.selected = {'app.js'};
    fs.gate!.complete();
    expect(await moving, isNull);
    expect(fs.renames, [('/work/app.js', '/dest/app.js'), ('/work/index.html', '/dest/index.html')]);
    expect(browser.path, '/live');
    expect(browser.selected, {'app.js'});

    await browser.go('/dest');
    fs.gate = Completer();
    final deleting = browser.delete(const [app, index], from: '/dest');
    await browser.go('/live');
    fs.gate!.complete();
    expect(await deleting, isNull);
    expect(fs.deletes, ['/dest/app.js', '/dest/index.html']);

    expect(await browser.chmod(app, 0x1ed, from: '/work'), isNull);
    expect(fs.chmods, ['/work/app.js']);
  });

  Future<void> pump(WidgetTester tester, ProviderContainer scope, Widget child) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light, Accent.blue, 14, null, null).copyWith(platform: TargetPlatform.windows),
          home: Scaffold(body: child),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  // Desktop rows drag at once; Android ones after a long press.
  final desktop = TargetPlatformVariant.only(TargetPlatform.windows);

  Future<void> drag(WidgetTester tester, Finder from, Finder to) async {
    final gesture = await tester.startGesture(tester.getCenter(from));
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    await gesture.moveTo(tester.getCenter(to));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
  }

  testWidgets('delete keeps to the folder it was asked in when the pane moves on under the dialog', (tester) async {
    final (scope, browser, fs) = setUpBrowser({
      '/work': const [index],
      '/live': const [index],
    }, '/work');
    await pump(tester, scope, FilePane(browser: browser));
    await tester.tap(find.text('index.html'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    await browser.go('/live');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(fs.deletes, ['/work/index.html']);
  });

  testWidgets('rename keeps to the folder it was asked in when the pane moves on under the dialog', (tester) async {
    final (scope, browser, fs) = setUpBrowser({
      '/work': const [index],
      '/live': const [index],
    }, '/work');
    await pump(tester, scope, FilePane(browser: browser));
    await tester.tap(find.text('index.html'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    await browser.go('/live');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'home.html');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(fs.renames, [('/work/index.html', '/work/home.html')]);
    expect(browser.selected, isEmpty);
  });

  testWidgets('"Open with" reads from the host it was asked on when the pane changes host under the dialog', (
    tester,
  ) async {
    const image = FileEntry('p.png', FileKind.file, size: 10);
    final (scope, browser, fs) = setUpBrowser({
      '/work': const [image],
    }, '/work');
    browser.host = const Host(id: HostId('a'), label: 'a', address: 'a.test', username: 'u');
    await pump(tester, scope, FilePane(browser: browser));
    await tester.tap(find.text('p.png'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open with…'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(AppToggleRow));
    final other = _FakeFs();
    browser
      ..host = const Host(id: HostId('b'), label: 'b', address: 'b.test', username: 'u')
      ..fs = other;
    await tester.tap(find.widgetWithText(FilledButton, 'Open'));
    await tester.pumpAndSettle();
    expect(other.looked, isEmpty);
    expect(fs.looked, ['/work/p.png']);
  });

  testWidgets('a drop on a row asks first, updates the tree, and can stop asking', (tester) async {
    const proj = FileEntry('proj', FileKind.directory), dest = FileEntry('dest', FileKind.directory);
    final (scope, browser, fs) = setUpBrowser({
      '/': const [FileEntry('work', FileKind.directory)],
      '/work': const [dest, proj, index],
      '/work/dest': const [FileEntry('old', FileKind.directory)],
    }, '/work');
    await pump(tester, scope, FilePane(browser: browser, sidebar: DirectoryTree(browser: browser)));
    final tree = find.byType(DirectoryTree);
    Finder inTree(String name) => find.descendant(of: tree, matching: find.text(name));
    Finder inList(String name) => find.descendant(of: find.byType(ListView).last, matching: find.text(name));
    // List the target in the tree, so that it is cached and not the folder shown.
    await browser.go('/work/dest');
    await browser.go('/work');
    await tester.pumpAndSettle();
    expect(inTree('old'), findsOneWidget);

    await drag(tester, inList('proj'), inList('dest'));
    expect(find.text('Move "proj" from /work to /work/dest?'), findsOneWidget);
    await tester.tap(find.text("Don't show again"));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(fs.renames, isEmpty);
    expect(scope.read(settingsProvider).get(SettingKeys.confirmFileDrop), isTrue, reason: 'cancel keeps asking');

    await drag(tester, inList('proj'), inList('dest'));
    await tester.tap(find.text("Don't show again"));
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(fs.renames, [('/work/proj', '/work/dest/proj')]);
    expect(inList('proj'), findsNothing);
    expect(inTree('proj'), findsOneWidget, reason: 'the tree lists the target again');
    for (var i = 0; i < 200 && scope.read(settingsProvider).get(SettingKeys.confirmFileDrop); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(scope.read(settingsProvider).get(SettingKeys.confirmFileDrop), isFalse);

    await drag(tester, inList('index.html'), inList('dest'));
    expect(find.text('Confirm'), findsNothing);
    expect(fs.renames.last, ('/work/index.html', '/work/dest/index.html'));
  }, variant: desktop);

  testWidgets('a drop on another pane asks to copy and queues only once confirmed', (tester) async {
    final (scope, left, _) = setUpBrowser({
      '/work': const [app, index],
    }, '/work');
    final right = FileBrowser(scope.read(connectionManagerProvider));
    addTearDown(right.dispose);
    await right.openLocation(
      FileLocation(id: 'there', label: 'web', open: () async => _FakeFs(dirs: {'/': const []})),
    );
    left.selected = {'app.js', 'index.html'};
    await pump(
      tester,
      scope,
      Row(
        children: [
          Expanded(
            child: FilePane(browser: left, panes: [left, right]),
          ),
          Expanded(
            child: FilePane(browser: right, panes: [left, right]),
          ),
        ],
      ),
    );
    await drag(tester, find.text('app.js'), find.byType(FilePane).last);
    expect(find.text('Copy 2 items from /work to web:/?'), findsOneWidget);
    expect(queue.queued, isEmpty);
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(queue.queued.single.$1, ['/work/app.js', '/work/index.html']);
    expect(queue.queued.single.$2, '/');
  }, variant: desktop);
}
