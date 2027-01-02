import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/application/bookmarks.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/portable_directory.dart';
import 'package:sshairy/l10n/app_localizations.dart';

void main() {
  test('linked bookmark keys use host identity even with duplicate or renamed labels', () {
    FileLocation server(String? id, {String label = 'Ubuntu'}) => FileLocation(
      id: 'link:terminal:session',
      label: label,
      kind: FileLocationKind.server,
      hostId: id == null ? null : HostId(id),
      open: () => throw UnimplementedError(),
    );

    expect(server('a').bookmarkKey, 'a');
    expect(server('b').bookmarkKey, 'b');
    expect(server('a', label: 'Renamed').bookmarkKey, 'a');
    expect(server(null).bookmarkKey, isNull);
    expect(server('').bookmarkKey, isNull);
    expect(server(Bookmarks.local).bookmarkKey, isNull);
    FileLocation phone(String id) => FileLocation(id: id, label: 'Phone', open: () => throw UnimplementedError());
    expect(phone('phone').bookmarkKey, Bookmarks.local);
    expect(phone('link:other').bookmarkKey, isNull);
  });

  test('bookmark aliases persist across reload, update, clear, and drop on removal', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));

    final initial = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    initial.read(bookmarksProvider);
    final bookmarks = initial.read(bookmarksProvider.notifier);

    await bookmarks.toggle('host-a', '/var/log');
    await bookmarks.setAlias('host-a', '/var/log', '  系统\n日志  ');
    expect(bookmarks.aliasOf('host-a', '/var/log'), '系统 日志');
    initial.dispose();

    final reloaded = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(reloaded.dispose);
    reloaded.read(bookmarksProvider);
    final reloadedNotifier = reloaded.read(bookmarksProvider.notifier);
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), '系统 日志');

    // Unchanged alias is a no-op and does not emit a spurious state change.
    var emissions = 0;
    reloaded.listen(bookmarksProvider, (_, _) => emissions++);
    await reloadedNotifier.setAlias('host-a', '/var/log', '  系统 日志  ');
    expect(emissions, 0);

    await reloadedNotifier.setAlias('host-a', '/var/log', 'x' * 120);
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), 'x' * Bookmarks.maxAliasLength);
    expect(emissions, 1);

    await reloadedNotifier.setAlias('host-a', '/var/log', '   ');
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), isNull);

    await reloadedNotifier.setAlias('host-a', '/var/log', '待删除');
    await reloadedNotifier.toggle('host-a', '/var/log');
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), isNull);
  });

  test('bookmarks without aliases remain readable and replaceSynced prunes removed aliases', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-sync-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/bookmarks.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'bookmarks': {
          'host-a': ['/keep', '/drop'],
        },
        'localPortable': <String, Object?>{},
        'localMapped': <String, Object?>{},
      }),
    );

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);
    expect(bookmarks.aliasOf('host-a', '/keep'), isNull);

    await bookmarks.setAlias('host-a', '/keep', '保留目录');
    await bookmarks.setAlias('host-a', '/drop', '移除目录');
    await bookmarks.replaceSynced({
      'host-a': ['/keep'],
    });
    expect(bookmarks.aliasOf('host-a', '/keep'), '保留目录');
    expect(bookmarks.aliasOf('host-a', '/drop'), isNull);
  });

  test('local bookmark aliases drop on toggle, migrate on mapLocal, and prune on replacePortable', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-local-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final folderA = Directory('${dir.path}/a')..createSync();
    final folderB = Directory('${dir.path}/b')..createSync();

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);

    await bookmarks.toggle(Bookmarks.local, folderA.path);
    await bookmarks.setAlias(Bookmarks.local, folderA.path, '本地工作区');
    expect(bookmarks.aliasOf(Bookmarks.local, folderA.path), '本地工作区');

    final idA = bookmarks.portableLocal.keys.single;
    await bookmarks.mapLocal(idA, folderB.path);
    expect(bookmarks.aliasOf(Bookmarks.local, folderA.path), isNull);
    expect(bookmarks.aliasOf(Bookmarks.local, folderB.path), '本地工作区');

    await bookmarks.replacePortable(const <String, PortableDirectory>{});
    expect(bookmarks.aliasOf(Bookmarks.local, folderB.path), isNull);

    await bookmarks.toggle(Bookmarks.local, folderA.path);
    await bookmarks.setAlias(Bookmarks.local, folderA.path, '临时目录');
    await bookmarks.toggle(Bookmarks.local, folderA.path);
    expect(bookmarks.aliasOf(Bookmarks.local, folderA.path), isNull);
  });

  test('malformed non-map aliases fail bookmarks.json validation', () {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-bad-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/bookmarks.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'bookmarks': {
          'host-a': ['/var/log'],
        },
        'aliases': ['not-a-map'],
      }),
    );

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    expect(() => container.read(bookmarksProvider), throwsA(isA<Object>()));
  });

  test('add saves an optional alias with the bookmark for remote and local bookmarks', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-toggle-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final folder = Directory('${dir.path}/local-folder')..createSync();

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);

    await bookmarks.add('host-a', '/etc', alias: '  配置  ');
    await bookmarks.add('host-a', '/tmp', alias: '   ');
    await bookmarks.add(Bookmarks.local, folder.path, alias: '本地目录');
    expect(container.read(bookmarksProvider)['host-a'], ['/etc', '/tmp']);
    expect(bookmarks.aliasOf('host-a', '/etc'), '配置');
    expect(bookmarks.aliasOf('host-a', '/tmp'), isNull);
    expect(bookmarks.aliasOf(Bookmarks.local, folder.path), '本地目录');
    container.dispose();

    final reloaded = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(reloaded.dispose);
    reloaded.read(bookmarksProvider);
    final reloadedNotifier = reloaded.read(bookmarksProvider.notifier);
    expect(reloadedNotifier.aliasOf('host-a', '/etc'), '配置');
    expect(reloadedNotifier.aliasOf('host-a', '/tmp'), isNull);
    expect(reloadedNotifier.aliasOf(Bookmarks.local, folder.path), '本地目录');
  });

  test('add keeps a folder bookmarked meanwhile and reports a full list', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-add-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);

    for (final (key, path) in [('host-a', '/etc'), (Bookmarks.local, dir.path)]) {
      await bookmarks.toggle(key, path);
      expect(await bookmarks.add(key, path, alias: 'x'), isTrue);
      expect(await bookmarks.add(key, path, alias: ''), isTrue);
      expect(container.read(bookmarksProvider)[key], [path]);
      expect(bookmarks.aliasOf(key, path), 'x', reason: 'a blank name leaves the alias alone');
    }

    await bookmarks.replaceSynced({
      'host-a': [for (var i = 0; i < Bookmarks.maxPerHost; i++) '/d$i'],
    });
    expect(await bookmarks.add('host-a', '/new', alias: 'n'), isFalse);
    expect(await bookmarks.add('host-a', '/d0', alias: 'zero'), isTrue);
    expect(container.read(bookmarksProvider)['host-a'], hasLength(Bookmarks.maxPerHost));
    expect(bookmarks.aliasOf('host-a', '/new'), isNull);
  });

  testWidgets('bookmarking a folder asks for an alias and never removes it', (t) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-ui-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory('${dir.path}/data').createSync();
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue('${dir.path}/data')]);
    addTearDown(scope.dispose);
    final b = FileBrowser(scope.read(connectionManagerProvider));
    addTearDown(b.dispose);
    await t.runAsync(() => b.open(null, const NoPrompts(), at: dir.path));
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: FilePane(browser: b)),
        ),
      ),
    );
    await t.pumpAndSettle();
    final bookmarks = scope.read(bookmarksProvider.notifier);

    Future<void> ask() async {
      await t.tap(find.byTooltip('Bookmarks'));
      await t.pumpAndSettle();
      await t.tap(find.text('Bookmark this folder'));
      await t.pumpAndSettle();
    }

    await ask();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(scope.read(bookmarksProvider), isEmpty);

    await ask();
    // Something else bookmarks the same folder while the dialog is open.
    await t.runAsync(() => bookmarks.toggle(Bookmarks.local, b.path));
    await t.enterText(find.byType(TextField).last, 'work');
    await t.tap(find.text('Save'));
    for (var i = 0; i < 50 && bookmarks.aliasOf(Bookmarks.local, b.path) == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(scope.read(bookmarksProvider)[Bookmarks.local], [b.path]);
    expect(bookmarks.aliasOf(Bookmarks.local, b.path), 'work');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  test('reorder persists host and local bookmark order while keeping aliases intact', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-reorder-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final localA = Directory('${dir.path}/a')..createSync();
    final localB = Directory('${dir.path}/b')..createSync();
    final localC = Directory('${dir.path}/c')..createSync();

    final initial = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    initial.read(bookmarksProvider);
    final bookmarks = initial.read(bookmarksProvider.notifier);

    await bookmarks.add('host-a', '/one', alias: '第一');
    await bookmarks.add('host-a', '/two', alias: '第二');
    await bookmarks.add('host-a', '/three', alias: '第三');

    await bookmarks.reorder('host-a', 0, 2);
    expect(initial.read(bookmarksProvider)['host-a'], ['/two', '/three', '/one']);
    expect(bookmarks.aliasOf('host-a', '/one'), '第一');
    expect(bookmarks.aliasOf('host-a', '/two'), '第二');
    expect(bookmarks.aliasOf('host-a', '/three'), '第三');

    // Same-index and out-of-range moves are no-ops.
    var emissions = 0;
    initial.listen(bookmarksProvider, (_, _) => emissions++);
    await bookmarks.reorder('host-a', 1, 1);
    await bookmarks.reorder('host-a', -1, 1);
    await bookmarks.reorder('host-a', 0, 9);
    await bookmarks.reorder('missing-host', 0, 1);
    expect(emissions, 0);

    await bookmarks.add(Bookmarks.local, localA.path, alias: 'A');
    await bookmarks.add(Bookmarks.local, localB.path, alias: 'B');
    await bookmarks.add(Bookmarks.local, localC.path, alias: 'C');
    await bookmarks.reorder(Bookmarks.local, 2, 0);
    expect(initial.read(bookmarksProvider)[Bookmarks.local], [localC.path, localA.path, localB.path]);
    expect(bookmarks.aliasOf(Bookmarks.local, localC.path), 'C');

    // Local same-index and out-of-range moves skip writing bookmarks.json and emit no state update.
    final bookmarksFile = File('${dir.path}/bookmarks.json');
    final beforeLocalJson = bookmarksFile.readAsStringSync();
    var localEmissions = 0;
    final sub = initial.listen(bookmarksProvider, (_, _) => localEmissions++);
    await bookmarks.reorder(Bookmarks.local, 1, 1);
    await bookmarks.reorder(Bookmarks.local, -1, 0);
    await bookmarks.reorder(Bookmarks.local, 0, 9);
    await bookmarks.reorder(Bookmarks.local, 9, 0);
    sub.close();
    expect(localEmissions, 0);
    expect(bookmarksFile.readAsStringSync(), beforeLocalJson);
    initial.dispose();

    final reloaded = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(reloaded.dispose);
    expect(reloaded.read(bookmarksProvider)['host-a'], ['/two', '/three', '/one']);
    expect(reloaded.read(bookmarksProvider)[Bookmarks.local], [localC.path, localA.path, localB.path]);
    expect(reloaded.read(bookmarksProvider.notifier).aliasOf('host-a', '/one'), '第一');
    expect(reloaded.read(bookmarksProvider.notifier).aliasOf(Bookmarks.local, localC.path), 'C');
  });

  testWidgets('bookmark popover reorders inline without closing and taps navigate', (t) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-inline-reorder-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory('${dir.path}/data').createSync();
    final dirA = Directory('${dir.path}/one')..createSync();
    final dirB = Directory('${dir.path}/two')..createSync();

    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue('${dir.path}/data')]);
    addTearDown(scope.dispose);
    final bookmarks = scope.read(bookmarksProvider.notifier);
    await t.runAsync(() async {
      await bookmarks.add(Bookmarks.local, dirA.path, alias: 'FirstBookmark');
      await bookmarks.add(Bookmarks.local, dirB.path, alias: 'SecondBookmark');
    });

    final b = FileBrowser(scope.read(connectionManagerProvider));
    addTearDown(b.dispose);
    await t.runAsync(() => b.open(null, const NoPrompts(), at: dir.path));
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: buildTheme(Brightness.light, Accent.blue, AppFonts.uiSize, null, null, InterfaceStyle.dew),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: FilePane(browser: b)),
        ),
      ),
    );
    await t.pumpAndSettle();

    await t.tap(find.byTooltip('Bookmarks'));
    await t.pumpAndSettle();
    expect(find.text('FirstBookmark'), findsOneWidget);
    expect(find.text('SecondBookmark'), findsOneWidget);
    expect(find.text('Reorder bookmarks'), findsNothing);

    // Dragging a bookmark row vertically with a mouse reorders inline and keeps the popover open.
    await t.dragFrom(t.getCenter(find.text('FirstBookmark')), const Offset(0, 48), kind: PointerDeviceKind.mouse);
    await t.pumpAndSettle();
    for (var i = 0; i < 50 && scope.read(bookmarksProvider)[Bookmarks.local]?.first != dirB.path; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(scope.read(bookmarksProvider)[Bookmarks.local], [dirB.path, dirA.path]);
    expect(find.text('FirstBookmark'), findsOneWidget);
    expect(find.text('SecondBookmark'), findsOneWidget);

    // Tapping the drag handle neither navigates nor closes the popover.
    final handles = find.byIcon(AppIcons.drag_indicator);
    expect(handles, findsNWidgets(2));
    await t.tap(handles.first);
    await t.pumpAndSettle();
    expect(b.path, dir.path);
    expect(find.text('SecondBookmark'), findsOneWidget);

    // Dragging the trailing handle reorders back without closing.
    await t.drag(handles.first, const Offset(0, 48));
    await t.pumpAndSettle();
    for (var i = 0; i < 50 && scope.read(bookmarksProvider)[Bookmarks.local]?.first != dirA.path; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(scope.read(bookmarksProvider)[Bookmarks.local], [dirA.path, dirB.path]);
    expect(find.text('SecondBookmark'), findsOneWidget);

    // A mouse click with minor vertical jitter (< 6 px slop) still navigates instead of starting a drag.
    final jitterClick = await t.startGesture(t.getCenter(find.text('FirstBookmark')), kind: PointerDeviceKind.mouse);
    await jitterClick.moveBy(const Offset(0, 3));
    await t.pump();
    await jitterClick.up();
    for (var i = 0; i < 50 && b.path != dirA.path; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(b.path, dirA.path);
    expect(find.text('SecondBookmark'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('bookmark popover scrolls long touch lists and unmapped entries without overflow', (t) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-scroll-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory('${dir.path}/data').createSync();
    final folders = [for (var i = 0; i < 16; i++) Directory('${dir.path}/f$i')..createSync()];

    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue('${dir.path}/data')]);
    addTearDown(scope.dispose);
    final bookmarks = scope.read(bookmarksProvider.notifier);
    await t.runAsync(() async {
      await bookmarks.replacePortable({
        for (var i = 0; i < 12; i++)
          for (final entry in [PortableDirectory('/nonexistent/sshairy-missing-$i', platform: 'linux')]) entry.id: entry,
      });
      for (var i = 0; i < folders.length; i++) {
        await bookmarks.add(Bookmarks.local, folders[i].path, alias: 'Folder$i');
      }
    });

    final b = FileBrowser(scope.read(connectionManagerProvider));
    addTearDown(b.dispose);
    await t.runAsync(() => b.open(null, const NoPrompts(), at: dir.path));
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: FilePane(browser: b)),
        ),
      ),
    );
    await t.pumpAndSettle();

    await t.tap(find.byTooltip('Bookmarks'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    // Touch-swiping vertically scrolls the combined unmapped + bookmark list instead of hijacking into reorder.
    final beforeOrder = List<String>.of(scope.read(bookmarksProvider)[Bookmarks.local]!);
    final scrollable = find.byType(CustomScrollView).last;
    await t.drag(scrollable, const Offset(0, -320));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(scope.read(bookmarksProvider)[Bookmarks.local], beforeOrder);
    expect(find.text('Folder0'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
