import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/window_brand_icon.dart';
import 'package:sshairy/l10n/app_localizations.dart';
import 'package:sshairy/platform/desktop_window.dart';

void main() {
  testWidgets('macOS menus follow the resolved locale in both directions', (
    tester,
  ) async {
    const channel = MethodChannel('test/macMenu');
    final updates = <Map<String, String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'initialize') return {'customChrome': false};
      if (call.method == 'menuTitles') {
        updates.add(Map<String, String>.from(call.arguments as Map));
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final window = DesktopWindow(
      platform: TargetPlatform.macOS,
      channel: channel,
    );
    await window.initialize();
    Future<void> show(Locale? locale) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          home: WindowBrandIcon(window: window, child: const SizedBox()),
        ),
      );
      await tester.pumpAndSettle();
    }

    tester.binding.platformDispatcher.localesTestValue = const [
      Locale('zh', 'CN'),
    ];
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
    await show(null);
    await show(const Locale('en'));
    await show(const Locale('zh'));
    expect(updates.map((m) => m['macMenuEdit']), ['编辑', 'Edit', '编辑']);
    expect(updates.first['macMenuView'], '显示');
    expect(updates.first['macMenuWindow'], '窗口');
    expect(updates.first['macMenuHelp'], '帮助');
    expect(updates.first['macMenuFindNext'], '查找下一个');
    expect(updates.first['macMenuQuitApp'], '退出 Sshairy');
    expect(updates.last, updates.first);

    final xib = File('macos/Runner/Base.lproj/MainMenu.xib').readAsStringSync();
    final items = RegExp(r'<menuItem title="(?!APP_NAME")([^"]+)"([^>]*)>')
        .allMatches(xib);
    for (final item in items) {
      final key = RegExp(r'identifier="([^"]+)"').firstMatch(item[2]!)?[1];
      expect(key, isNotNull, reason: item[1]);
      expect(updates[1][key], item[1]!.replaceAll('APP_NAME', 'Sshairy'));
      expect(updates.first[key], isNotEmpty);
    }
  });
}
