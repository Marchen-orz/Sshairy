import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/files/application/bookmarks.dart';
import 'package:sshairy/foundation/data_dir.dart';

void main() {
  test('bookmark aliases persist across reload, update, clear, and drop on removal', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-bookmark-alias-');
    addTearDown(() => dir.deleteSync(recursive: true));

    final initial = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    initial.read(bookmarksProvider);
    final bookmarks = initial.read(bookmarksProvider.notifier);

    await bookmarks.toggle('host-a', '/var/log');
    await bookmarks.setAlias('host-a', '/var/log', '  系统日志  ');
    expect(bookmarks.aliasOf('host-a', '/var/log'), '系统日志');
    initial.dispose();

    final reloaded = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(reloaded.dispose);
    reloaded.read(bookmarksProvider);
    final reloadedNotifier = reloaded.read(bookmarksProvider.notifier);
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), '系统日志');

    await reloadedNotifier.setAlias('host-a', '/var/log', '运行日志');
    expect(reloadedNotifier.aliasOf('host-a', '/var/log'), '运行日志');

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
}
