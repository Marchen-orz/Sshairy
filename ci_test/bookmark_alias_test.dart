import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/files/application/bookmarks.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/portable_directory.dart';

void main() {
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

  test('toggle accepts an optional initial alias atomically for remote and local bookmarks', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-toggle-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final folder = Directory('${dir.path}/local-folder')..createSync();

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);

    await bookmarks.toggle('host-a', '/etc', alias: '  配置  ');
    await bookmarks.toggle('host-a', '/tmp', alias: '   ');
    await bookmarks.toggle(Bookmarks.local, folder.path, alias: '本地目录');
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
}
