import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/scrolling.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/files/presentation/files_page.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/l10n/app_localizations.dart';

void main() {
  testWidgets('both file thumbs drag clear of the divider and window resize strip', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-scroll-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [dataDirProvider.overrideWithValue(dir.path)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          scrollBehavior: const AppScrollBehavior(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: active,
              builder: (_, visible, _) => FilesPage(active: visible),
            ),
          ),
        ),
      ),
    );
    final panes = find.byType(FilePane);
    for (final pane in tester.widgetList<FilePane>(panes)) {
      pane.browser
        ..fs = localFiles
        ..status = BrowserStatus.ready
        ..path = dir.path
        ..entries = [for (var i = 0; i < 60; i++) FileEntry('file-$i', FileKind.file)]
        ..setFilter('file');
    }
    active.value = true;
    await tester.pumpAndSettle();
    final divider = find.byKey(const ValueKey('files-divider-top'));
    final split = tester.getRect(divider);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    for (final pane in [panes.first, panes.last]) {
      final list = find.descendant(of: pane, matching: find.byType(ListView));
      final scroll = tester.widget<ListView>(list).controller!;
      final bounds = tester.getRect(list);
      // Probe half a pixel inside each side of the visible thumb.
      for (final inset in [ScrollSize.edgeInset + .5, ScrollSize.gutter - .5]) {
        scroll.jumpTo(0);
        await tester.pumpAndSettle();
        final start = Offset(bounds.right - inset, bounds.top + 10);
        expect(split.contains(start), isFalse);
        await mouse.moveTo(start);
        await tester.pumpAndSettle();
        await mouse.down(start);
        await mouse.moveBy(const Offset(0, 20));
        await mouse.moveBy(const Offset(0, 60));
        await mouse.up();
        await tester.pumpAndSettle();
        expect(scroll.offset, greaterThan(0), reason: 'thumb drag at $start, inset $inset');
        expect(tester.getRect(divider), split);
      }
    }
    await mouse.removePointer();
    await tester.drag(divider, const Offset(30, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(tester.getRect(divider).left, greaterThan(split.left));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
