import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _Fs implements FileSystem {
  @override
  PathStyle get style => PathStyle.posix;
  @override
  bool get canChmod => false;
  @override
  Future<String> home() async => '/srv';
  @override
  Future<String> resolve(String path) async => path;
  @override
  Future<FileEntry?> stat(String path) async => null;
  @override
  Future<void> close() async {}
  @override
  Future<List<FileEntry>> list(String dir) async => dir == '/srv'
      ? [FileEntry('app.js', FileKind.file, size: 18342, modified: DateTime(2026, 12, 28, 21, 24))]
      : const [];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  testWidgets('file list columns resize at their borders and are kept', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(800, 240);
    addTearDown(t.view.reset);
    final dir = Directory.systemTemp.createTempSync('sshairy-columns-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final scope = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(scope.dispose);
    final b = FileBrowser(scope.read(connectionManagerProvider));
    addTearDown(b.dispose);
    await b.openLocation(FileLocation(id: 'a', label: 'API', open: () async => _Fs()));
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light, Accent.blue, 14).copyWith(platform: TargetPlatform.windows),
          home: Scaffold(body: FilePane(browser: b)),
        ),
      ),
    );
    await t.pumpAndSettle();

    double stored(DoubleSetting column) => scope.read(settingsProvider).get(column);
    Finder border(DoubleSetting column) => find.byKey(ValueKey('file-column-${column.key}'));
    double x(DoubleSetting column) => t.getCenter(border(column)).dx;
    final (modified, size, mode) = (
      SettingKeys.fileModifiedWidth,
      SettingKeys.fileSizeWidth,
      SettingKeys.fileModeWidth,
    );
    final date = find.textContaining('21:24');

    /// Runs [change] and waits until the settings file has taken it.
    Future<void> saving(Future<void> Function() change) async {
      final before = scope.read(settingsProvider);
      await change();
      for (var i = 0; i < 300 && identical(scope.read(settingsProvider), before); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 10));
      }
      await t.pumpAndSettle();
    }

    Future<void> drag(DoubleSetting column, double by) async {
      final pointer = await t.startGesture(t.getCenter(border(column)), kind: PointerDeviceKind.mouse);
      await pointer.moveBy(Offset(by.sign * 4, 0));
      await pointer.moveBy(Offset(by - by.sign * 4, 0));
      await t.pump();
      await saving(pointer.up);
    }

    final starts = {
      for (final c in [modified, size, mode]) c: x(c),
    };
    final sort = b.sort;

    // The border follows the pointer and the others stay; the row moves with its header.
    final dateAt = t.getTopLeft(date).dx;
    await drag(modified, -60);
    expect(x(modified), closeTo(starts[modified]! - 60, 4));
    expect(x(size), starts[size]);
    expect(x(mode), starts[mode]);
    expect(t.getTopLeft(date).dx - dateAt, closeTo(x(modified) - starts[modified]!, .01));
    expect(t.getTopLeft(find.text('Modified')).dx, closeTo(t.getTopLeft(date).dx, .01));
    expect(stored(modified), closeTo(188, 4));
    expect(stored(size), size.defaultValue);
    expect(b.sort, sort);

    // Widening one column takes from its neighbour, down to that one's minimum.
    final both = stored(size) + stored(mode);
    await drag(mode, 500);
    expect(stored(mode), mode.min);
    expect(stored(size) + stored(mode), closeTo(both, .01));
    await drag(modified, -700);
    expect(t.getSize(find.text('app.js')).width, greaterThan(0));
    expect(t.takeException(), isNull);

    // A narrow pane squeezes what it shows, not what is stored.
    final wide = stored(modified);
    t.view.physicalSize = const Size(400, 240);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(stored(modified), wide);
    t.view.physicalSize = const Size(800, 240);
    await t.pumpAndSettle();

    Future<void> reset(DoubleSetting column) async {
      await t.tap(border(column));
      await t.pump(const Duration(milliseconds: 60));
      await saving(() => t.tap(border(column)));
    }

    await reset(modified);
    await reset(mode);
    for (final c in [modified, size, mode]) {
      expect(stored(c), c.defaultValue);
      expect(x(c), starts[c]);
    }
    expect(b.sort, sort);

    Focus.of(t.element(find.descendant(of: border(size), matching: find.byType(ColoredBox)))).requestFocus();
    await t.pump();
    await saving(() => t.sendKeyEvent(LogicalKeyboardKey.arrowLeft));
    expect(stored(modified), modified.defaultValue - 8);
    expect(stored(size), size.defaultValue + 8);

    await t.tap(find.text('Modified'));
    await t.pump();
    expect(b.sort, isNot(sort));
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
