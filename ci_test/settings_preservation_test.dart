import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';

/// A value or key this build cannot use must survive a rewrite: the build that understands it may read
/// the file next, and restoring an older snapshot would drop every change made after it.
void main() {
  Settings read(Map<String, Object?> json) => Settings.fromJson(json.cast<String, dynamic>());

  test('a value this build cannot use reads as the default and survives a rewrite', () {
    final settings = read({'themeMode': 'sakura', 'fontSize': 99});

    expect(settings.get(SettingKeys.themeMode).name, 'system');
    expect(settings.get(SettingKeys.fontSize), SettingKeys.fontSize.defaultValue);
    expect(settings.toJson()['themeMode'], 'sakura');
    expect(settings.toJson()['fontSize'], 99);
  });

  test('a key this build does not know survives a rewrite', () {
    final settings = read({
      'themeMode': 'dark',
      'futureSetting': {'a': 1},
    });

    expect(settings.get(SettingKeys.themeMode).name, 'dark');
    expect(settings.toJson()['futureSetting'], {'a': 1});
    expect(settings.toJson()['themeMode'], 'dark');
  });

  test('changing a preserved setting stores the new value', () {
    final settings = read({'fontSize': 99}).copyWith({SettingKeys.fontSize.key: 16.0});

    expect(settings.get(SettingKeys.fontSize), 16.0);
    expect(settings.toJson()['fontSize'], 16.0);
  });

  test('the file envelope never becomes a preserved setting', () {
    final json = read({'schemaVersion': 1, 'revision': 9}).toJson();

    expect(json['schemaVersion'], 1);
    expect(json['revision'], isNull);
    expect(json['themeMode'], 'system');
  });

  test('the store keeps an unusable value and an unknown key through a change', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-settings-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/settings.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'revision': 4,
        'themeMode': 'sakura',
        'futureSetting': 'kept',
        'accent': 'pink',
      }),
    );
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);

    final loaded = container.read(settingsProvider);
    expect(loaded.get(SettingKeys.themeMode).name, 'system', reason: 'an unusable value reads as its default');
    expect(loaded.get(SettingKeys.accent).name, 'pink');

    await container.read(settingsProvider.notifier).patch({'hostView': 'list'});
    final written = jsonDecode(File('${dir.path}/settings.json').readAsStringSync()) as Map<String, dynamic>;
    expect(written['themeMode'], 'sakura', reason: 'the raw value is never rewritten as a default');
    expect(written['futureSetting'], 'kept');
    expect(written['accent'], 'pink');
    expect(written['hostView'], 'list');
  });
}
