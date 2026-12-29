import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/floating_window.dart';
import 'package:sshairy/design/popup.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/files/adapters/large_text_editor.dart';
import 'package:sshairy/features/files/application/browser.dart';
import 'package:sshairy/features/files/application/file_systems.dart';
import 'package:sshairy/features/files/application/text_editor.dart';
import 'package:sshairy/features/files/presentation/file_pane.dart';
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  /// A pane on a real folder holding one file of each kind.
  Future<FileBrowser> show(WidgetTester t) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-keys-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/a.md').writeAsStringSync('# Title\n\nBody words');
    File('${dir.path}/b.txt').writeAsStringSync('plain');
    File('${dir.path}/e.txt').writeAsStringSync('row\n' * (LargeTextController.minLength ~/ 4 + 1));
    File('${dir.path}/c.png').writeAsBytesSync(_png);
    File('${dir.path}/d.log').writeAsStringSync('row\n' * (maxTextEditorBytes ~/ 4 + 1));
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
          home: FloatingWindowHost(
            child: Scaffold(body: FilePane(browser: b)),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    return b;
  }

  final bar = find.byType(FloatingWindowBar);

  Future<void> space(WidgetTester t, {required bool opens}) async {
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    for (var i = 0; i < 100 && bar.evaluate().isEmpty == opens; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 10));
    }
    await t.pumpAndSettle();
    expect(bar, opens ? findsOneWidget : findsNothing);
  }

  testWidgets('Space opens a preview and closes it again, back in the list', (t) async {
    final b = await show(t);
    for (final name in ['a.md', 'c.png', 'd.log']) {
      await t.tap(find.text(name));
      await t.pump(const Duration(milliseconds: 500));
      await space(t, opens: true);
      // Held down, or with an arrow in between, it stays.
      await t.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await t.pumpAndSettle();
      expect(bar, findsOneWidget, reason: name);
      expect(b.selection.single.name, name);
      await space(t, opens: false);
      // The list has the keys again.
      await space(t, opens: true);
      await space(t, opens: false);
    }
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: windows);

  testWidgets('Space closes after selecting text, but types in the source', (t) async {
    await show(t);
    await t.tap(find.text('a.md'));
    await t.pump(const Duration(milliseconds: 500));
    await space(t, opens: true);
    await t.tap(find.text('Body words', findRichText: true).last);
    await t.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus!.context!.findAncestorWidgetOfExactType<EditableText>(), isNotNull);
    await space(t, opens: false);

    await space(t, opens: true);
    await t.tap(find.byKey(const ValueKey('text-editor-md-toggle')));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pumpAndSettle();
    expect(bar, findsOneWidget);
    await t.tap(find.byKey(const ValueKey('text-editor-md-toggle')));
    await t.pumpAndSettle();
    await space(t, opens: false);

    await t.pumpWidget(const SizedBox.shrink());
  }, variant: windows);

  testWidgets('plain text previews close with Space until the text or the find bar is used', (t) async {
    await show(t);
    for (final name in ['b.txt', 'e.txt']) {
      await t.tap(find.text(name));
      await t.pump(const Duration(milliseconds: 500));
      await space(t, opens: true);
      await space(t, opens: false);

      // Clicking the text starts editing: Space no longer closes.
      await space(t, opens: true);
      await t.tapAt(t.getCenter(find.byType(IndexedStack).last));
      await t.pump(const Duration(milliseconds: 500));
      await t.sendKeyEvent(LogicalKeyboardKey.space);
      await t.pump(const Duration(milliseconds: 500));
      expect(bar, findsOneWidget, reason: name);
      await t.tap(find.byTooltip('Close'));
      await t.pumpAndSettle();
      expect(bar, findsNothing, reason: name);
    }

    await t.tap(find.text('b.txt'));
    await t.pump(const Duration(milliseconds: 500));
    await space(t, opens: true);
    await t.tap(find.byTooltip('Find'));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pumpAndSettle();
    expect(bar, findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: windows);

  testWidgets('a minimized preview closes with Space once restored', (t) async {
    await show(t);
    await t.tap(find.text('c.png'));
    await t.pump(const Duration(milliseconds: 500));
    await space(t, opens: true);
    await t.tap(find.byTooltip('Minimize'));
    await t.pumpAndSettle();
    await t.tap(find.text('c.png').last);
    await t.pumpAndSettle();
    await space(t, opens: false);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: windows);

  testWidgets('the menu offers a preview only where it differs from editing', (t) async {
    final b = await show(t);
    Future<List<String>> menu(String name) async {
      await t.tap(find.text(name), buttons: kSecondaryButton);
      await t.pumpAndSettle();
      final labels = [
        for (final label in ['Open', 'Edit', 'Preview'])
          if (find.descendant(of: find.byType(PopupRow), matching: find.text(label)).evaluate().isNotEmpty) label,
      ];
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      return labels;
    }

    expect(await menu('a.md'), ['Edit', 'Preview']);
    expect(await menu('b.txt'), ['Open']);
    expect(await menu('c.png'), ['Preview']);
    expect(await menu('d.log'), ['Preview']);
    b.host = const Host(id: HostId('h'), label: 'h', address: 'h.test', username: 'u');
    expect(await menu('a.md'), ['Edit', 'Preview']);
    expect(await menu('b.txt'), ['Edit']);
    expect(await menu('c.png'), ['Preview']);
    expect(await menu('d.log'), ['Preview']);
    b.host = null;
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: windows);
}
