import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _EnabledAi extends AiConfigurationController {
  @override
  AiConfiguration build() => AiConfiguration(
    enabled: true,
    profile: ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://example.invalid/v1', model: 'demo'),
  );
}

final _goal = find.byKey(const ValueKey('ai-agent-goal'));

Future<TextEditingController> _open(WidgetTester tester, String text) async {
  final dir = Directory.systemTemp.createTempSync('sshairy-airy-cursor-');
  final scope = ProviderContainer(
    overrides: [
      ...appOverrides(),
      dataDirProvider.overrideWithValue(dir.path),
      aiConfigurationProvider.overrideWith(_EnabledAi.new),
    ],
  );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    scope.dispose();
    dir.deleteSync(recursive: true);
  });
  await tester.runAsync(() => scope.read(agentConversationsProvider).ready);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: scope,
      child: const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: SizedBox(width: 360, child: AgentPanel())),
      ),
    ),
  );
  await tester.enterText(_goal, text);
  await tester.pump();
  return tester.widget<TextField>(_goal).controller!;
}

void main() {
  final mac = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets('Airy paints the caret at the same position it edits after a click and arrow keys', (tester) async {
    final controller = await _open(tester, 'one two');
    final field = find.descendant(of: _goal, matching: find.byType(EditableText));
    final render = tester.state<EditableTextState>(field).renderEditable;
    Offset caret(int index) => render.localToGlobal(render.getLocalRectForCaret(TextPosition(offset: index)).center);

    final end = caret(7);
    final middle = caret(4);
    expect(middle.dx, lessThan(end.dx));
    await tester.tapAt(middle, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(controller.selection.extentOffset, 4);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(render.selection, controller.selection);
    expect(render.selection!.extentOffset, 3);
    expect(caret(3).dx, lessThan(middle.dx));
    expect(render.getPositionForPoint(caret(3)).offset, 3);
    expect(render.getBoxesForSelection(const TextSelection(baseOffset: 1, extentOffset: 3)), isNotEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(caret(render.selection!.extentOffset), middle);
  }, variant: mac);

  testWidgets('Airy handles macOS horizontal keys and repeats without a native selector', (tester) async {
    final controller = await _open(tester, 'asdasaf');
    expect(controller.selection.extentOffset, 7);
    // Skip the native selector fallback that tester.sendKeyDownEvent simulates for macOS.
    await KeyEventSimulator.simulateKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(controller.selection.extentOffset, 6);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(controller.selection.extentOffset, 5);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(controller.selection.extentOffset, 6);
    expect(controller.text, 'asdasaf');

    // Type at the position reported back to the input method, then let the draft rebuild the panel.
    final value = TextEditingValue.fromJSON(tester.testTextInput.editingState!);
    tester.testTextInput.updateEditingValue(value.replaced(value.selection, '中'));
    await tester.pump();
    expect(controller.text, 'asdasa中f');
    expect(controller.selection.extentOffset, 7);
  }, variant: mac);

  testWidgets('Airy moves once per macOS key press and respects selected text', (tester) async {
    final controller = await _open(tester, '中👩‍💻文');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(controller.selection.extentOffset, '中👩‍💻'.length);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(controller.selection.textInside(controller.text), '👩‍💻');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(controller.selection.extentOffset, '中👩‍💻'.length);
    expect(controller.selection.isCollapsed, isTrue);
  }, variant: mac);

  testWidgets('Airy preserves native macOS word and line navigation', (tester) async {
    final controller = await _open(tester, 'first line\none two');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    expect(controller.selection.extentOffset, 'first line\none '.length);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(controller.selection.extentOffset, 'first line\n'.length);
  }, variant: mac);

  testWidgets('Airy leaves macOS arrow keys to the input method during composition', (tester) async {
    final controller = await _open(tester, 'ni');
    final composing = controller.value.copyWith(composing: const TextRange(start: 0, end: 2));
    tester.testTextInput.updateEditingValue(composing);
    await tester.pump();
    for (final key in [LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowRight]) {
      expect(await KeyEventSimulator.simulateKeyDownEvent(key), isFalse);
      await tester.sendKeyUpEvent(key);
      await tester.pump();
      expect(controller.value, composing);
    }
  }, variant: mac);
}
