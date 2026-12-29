import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/files/presentation/files_page.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

void main() {
  testWidgets('a hovered path segment shows over the page background', (t) async {
    await t.binding.setSurfaceSize(const Size(1600, 600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('sshairy-hover-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    final boundary = GlobalKey();
    await t.pumpWidget(
      ProviderScope(
        overrides: [dataDirProvider.overrideWithValue(dir.path)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: RepaintBoundary(
              key: boundary,
              // The workspace paints its background image between the scaffold and the page.
              child: ColoredBox(
                color: Colors.white,
                child: ValueListenableBuilder<bool>(
                  valueListenable: active,
                  builder: (_, visible, _) => FilesPage(active: visible),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    for (final pane in t.widgetList<FilePane>(find.byType(FilePane))) {
      pane.browser
        ..fs = localFiles
        ..status = BrowserStatus.ready
        ..path = Platform.isWindows ? r'C:\work\src' : '/work/src'
        ..entries = const [];
    }
    active.value = true;
    await t.pumpAndSettle();

    final segment = t.getRect(find.ancestor(of: find.text('work').first, matching: find.byType(InkWell)).first);
    Future<Color> corner() async {
      final box = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      late ByteData data;
      late int width;
      await t.runAsync(() async {
        final image = await box.toImage();
        width = image.width;
        data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        image.dispose();
      });
      // Inside the segment, beside its label.
      final at = box.globalToLocal(segment.centerLeft + const Offset(2, 0));
      return Color(0xFF000000 | data.getUint32((at.dy.floor() * width + at.dx.floor()) * 4) >> 8);
    }

    expect(await corner(), const Color(0xFFFFFFFF));
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(segment.center);
    await t.pumpAndSettle();
    expect(await corner(), isNot(const Color(0xFFFFFFFF)));
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
