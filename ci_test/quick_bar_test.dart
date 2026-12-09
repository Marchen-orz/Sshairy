import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/features/snippets/application/snippets.dart';
import 'package:sshairy/features/snippets/domain/key_sequence.dart';
import 'package:sshairy/features/snippets/domain/snippet.dart';
import 'package:sshairy/features/snippets/presentation/quick_bar.dart';
import 'package:sshairy/features/snippets/presentation/snippets_panel.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/result.dart';
import 'package:sshairy/foundation/shortcuts.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemorySettingsNotifier extends SettingsNotifier {
  _MemorySettingsNotifier([this.initial = const {}]);

  final Map<String, Object?> initial;

  @override
  Settings build() => Settings.fromJson(initial);

  @override
  Future<void> set<T>(SettingDef<T> definition, T value) async {
    final raw = definition.encode(value);
    if (!definition.accepts(raw)) {
      throw ArgumentError.value(value, definition.key);
    }
    state = state.copyWith({definition.key: definition.decode(raw)});
  }
}

class _MemorySnippets extends Snippets {
  @override
  List<Snippet> build() => [
    Snippet(id: 'tmux-next', label: 'Next window', text: r'\x02n', kind: SnippetKind.keys),
    Snippet(id: 'git-status', label: 'Git status', text: 'git status', tags: const ['git']),
  ];

  /// File IO never completes under the widget-test clock, so these tests keep snippets in memory.
  @override
  Future<void> save(Snippet snippet) async {
    final index = state.indexWhere((s) => s.id == snippet.id);
    state = index < 0 ? [...state, snippet] : ([...state]..[index] = snippet);
  }
}

Widget app(Widget child, {double textScale = 1, Brightness brightness = Brightness.light}) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  theme: ThemeData(brightness: brightness),
  home: Scaffold(
    body: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
      child: Align(alignment: Alignment.bottomCenter, child: child),
    ),
  ),
);

ProviderContainer _container([Map<String, Object?> settings = const {}]) {
  final container = ProviderContainer(
    overrides: [
      settingsProvider.overrideWith(() => _MemorySettingsNotifier(settings)),
      snippetsProvider.overrideWith(_MemorySnippets.new),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

QuickBarConfig _bar(ProviderContainer container) => container.read(settingsProvider).get(SettingKeys.quickBar);

void main() {
  test('quick bar configuration round trips, caps pins at 32 and rejects unusable keys', () {
    final raw = <String, Object?>{
      'visible': false,
      'pinned': ['tmux-next', 'literal'],
      'shortcuts': {'tmux-next': 'Ctrl+Alt+N', 'unpinned': 'Ctrl+Alt+U'},
    };
    final settings = Settings.fromJson({'quickBar': raw});
    final bar = settings.get(SettingKeys.quickBar);
    expect(bar.visible, isFalse);
    expect(bar.pinned, ['tmux-next', 'literal']);
    expect(bar.shortcuts, {'tmux-next': 'Ctrl+Alt+N', 'unpinned': 'Ctrl+Alt+U'});
    expect(settings.toJson()['quickBar'], raw);
    expect(SettingKeys.quickBar.agentExposed, isFalse);

    bool accepts(Map<String, Object?> value) => SettingKeys.quickBar.accepts({'visible': true, ...value});
    expect(accepts({'pinned': List.generate(32, (i) => 's$i')}), isTrue);
    expect(accepts({'pinned': List.generate(33, (i) => 's$i')}), isFalse);
    expect(
      accepts({
        'pinned': ['x', 'x'],
      }),
      isFalse,
    );
    expect(
      accepts({
        'shortcuts': {'x': 'N'},
      }),
      isFalse,
    );
    expect(
      accepts({
        'shortcuts': {'x': 'Ctrl+Alt+K', 'y': 'Alt+Control+K'},
      }),
      isFalse,
    );
    expect(accepts({'future': true}), isFalse);
    expect(const QuickBarConfig().withPin('a', true).withPin('b', true).withPin('a', false).pinned, ['b']);
  });

  test('the #11 item list reads as pins and keys, without its send mode', () {
    final bar = Settings.fromJson({
      'quickBar': {
        'visible': true,
        'items': [
          {'snippetId': 'tmux-next', 'sendMode': 'sequence', 'shortcut': 'Ctrl+Alt+N'},
          {'snippetId': 'literal', 'sendMode': 'text'},
        ],
      },
    }).get(SettingKeys.quickBar);
    expect(bar.pinned, ['tmux-next', 'literal']);
    expect(bar.shortcuts, {'tmux-next': 'Ctrl+Alt+N'});
    expect(SettingKeys.quickBar.encode(bar), {
      'visible': true,
      'pinned': ['tmux-next', 'literal'],
      'shortcuts': {'tmux-next': 'Ctrl+Alt+N'},
    });
  });

  test('snippet kind is stored only for key snippets and unknown kinds read as text', () {
    final text = Snippet(id: 'a', label: 'A', text: 'ls');
    expect(text.toJson().containsKey('kind'), isFalse);
    final keys = Snippet(id: 'b', label: 'B', text: r'\x02n', kind: SnippetKind.keys);
    expect(keys.toJson()['kind'], 'keys');
    expect(Snippet.fromJson(keys.toJson().cast<String, dynamic>()).kind, SnippetKind.keys);
    expect(Snippet.fromJson({'id': 'c', 'label': 'C', 'text': 'x', 'kind': 'macro'}).kind, SnippetKind.text);
  });

  test('quick bar bindings conflict with effective app keys and the legacy agent alias', () {
    final defaults = <String, String>{};
    final terminalPaste = ShortcutBinding.parse(AppShortcuts.defaultFor(AppShortcutAction.terminalPaste))!;
    final terminalPasteOverride = ShortcutBinding.parse('Ctrl+Alt+V')!;

    expect(AppShortcuts.conflictWithAny(defaults, terminalPaste), AppShortcutAction.terminalPaste);
    final overrides = AppShortcuts.withBinding(defaults, AppShortcutAction.terminalPaste, terminalPasteOverride);
    expect(AppShortcuts.conflictWithAny(overrides, terminalPaste), isNull);
    expect(AppShortcuts.conflictWithAny(overrides, terminalPasteOverride), AppShortcutAction.terminalPaste);

    final legacyAgent = ShortcutBinding.parse('Meta+Shift+A')!;
    expect(AppShortcuts.conflictWithAny(defaults, legacyAgent), AppShortcutAction.toggleAgent);
    final customizedAgent = AppShortcuts.withBinding(
      defaults,
      AppShortcutAction.toggleAgent,
      ShortcutBinding.parse('Ctrl+Alt+A')!,
    );
    expect(AppShortcuts.conflictWithAny(customizedAgent, legacyAgent), isNull);
    expect(
      AppShortcuts.conflictWithAny(
        AppShortcuts.withoutBinding(overrides, AppShortcutAction.terminalPaste),
        terminalPaste,
      ),
      AppShortcutAction.terminalPaste,
    );
  });

  test('quick bar settings survive a settings-store reload', () async {
    final dir = Directory.systemTemp.createTempSync('quick-bar-settings-');
    addTearDown(() => dir.deleteSync(recursive: true));
    const config = QuickBarConfig(visible: false, pinned: ['tmux-next'], shortcuts: {'tmux-next': 'Ctrl+Alt+N'});
    final initial = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    final notifier = initial.read(settingsProvider.notifier);
    final defaultConflict = const QuickBarConfig().withShortcut(
      'conflict',
      AppShortcuts.defaultFor(AppShortcutAction.commandPalette),
    );
    await expectLater(notifier.set(SettingKeys.quickBar, defaultConflict), throwsArgumentError);
    expect(initial.read(settingsProvider).get(SettingKeys.quickBar).shortcuts, isEmpty);

    await notifier.set(SettingKeys.quickBar, config);
    final appShortcutConflict = await notifier.patch({
      'shortcuts': {AppShortcutAction.terminalPaste.name: 'Ctrl+Alt+N'},
    });
    expect(appShortcutConflict, isA<Err<void>>());
    expect(initial.read(settingsProvider).shortcuts, isEmpty);
    initial.dispose();

    final restarted = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(restarted.dispose);
    expect(restarted.read(settingsProvider).get(SettingKeys.quickBar).toJson(), config.toJson());
  });

  test('a conflict already on disk does not block unrelated settings', () async {
    final dir = Directory.systemTemp.createTempSync('quick-bar-conflict-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // A later release may give a built-in action the key a snippet already uses.
    File('${dir.path}/settings.json').writeAsStringSync(
      jsonEncode({
        'quickBar': {
          'visible': true,
          'shortcuts': {'conflict': AppShortcuts.defaultFor(AppShortcutAction.commandPalette)},
        },
      }),
    );
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    final notifier = container.read(settingsProvider.notifier);
    await notifier.set(SettingKeys.confirmQuit, false);
    expect(await notifier.patch({'confirmQuit': true}), isA<Ok<void>>());
    expect(container.read(settingsProvider).get(SettingKeys.confirmQuit), isTrue);
  });

  test('deleting a snippet unpins it and clears its key', () async {
    final dir = Directory.systemTemp.createTempSync('quick-bar-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    final snippets = container.read(snippetsProvider.notifier);
    await snippets.save(Snippet(id: 'gone', label: 'Gone', text: r'\x02n', kind: SnippetKind.keys));
    await snippets.save(Snippet(id: 'kept', label: 'Kept', text: 'ls'));
    await container
        .read(settingsProvider.notifier)
        .set(
          SettingKeys.quickBar,
          const QuickBarConfig(pinned: ['gone', 'kept'], shortcuts: {'gone': 'Ctrl+Alt+G', 'kept': 'Ctrl+Alt+L'}),
        );
    await snippets.delete('gone');
    final bar = container.read(settingsProvider).get(SettingKeys.quickBar);
    expect(bar.pinned, ['kept']);
    expect(bar.shortcuts, {'kept': 'Ctrl+Alt+L'});
  });

  test('unknown quick bar data is preserved until explicitly replaced', () {
    final raw = {'future': 'keep this'};
    final settings = Settings.fromJson({'quickBar': raw, 'themeMode': 'dark'});
    expect(settings.get(SettingKeys.quickBar).pinned, isEmpty);
    expect(settings.toJson()['quickBar'], raw);
  });

  testWidgets('flat bar stays one compact row and sends the chosen item', (tester) async {
    String? sent;
    var managed = false;
    await tester.pumpWidget(
      app(
        QuickBarStrip(
          items: const [
            (id: 'previous', label: 'tmux previous', shortcut: 'Ctrl+Alt+P', hint: null, enabled: true),
            (id: 'next', label: 'tmux next', shortcut: null, hint: null, enabled: false),
          ],
          onSend: (id) => sent = id,
          onManage: () => managed = true,
          emptyLabel: 'Add shortcuts',
          manageLabel: 'Manage quick bar',
        ),
      ),
    );
    expect(tester.getSize(find.byType(QuickBarStrip)).height, 28);
    await tester.tap(find.text('tmux previous'));
    expect(sent, 'previous');
    await tester.tap(find.text('tmux next'));
    expect(sent, 'previous', reason: 'an unavailable entry must not send');
    await tester.tap(find.byKey(const ValueKey('quick-bar-manage')));
    expect(managed, isTrue);
    expect(find.byType(Card), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty bar offers management and narrow scaled bar scrolls without overflow', (tester) async {
    tester.view.physicalSize = const Size(320, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var managed = false;
    await tester.pumpWidget(
      app(
        QuickBarStrip(
          items: const [],
          onSend: (_) {},
          onManage: () => managed = true,
          emptyLabel: 'Add shortcuts',
          manageLabel: 'Manage quick bar',
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('quick-bar-empty')));
    expect(managed, isTrue);

    await tester.pumpWidget(
      app(
        QuickBarStrip(
          items: [
            for (var i = 0; i < 12; i++)
              (id: '$i', label: 'Long command $i', shortcut: null, hint: null, enabled: true),
          ],
          onSend: (_) {},
          onManage: () {},
          emptyLabel: 'Add shortcuts',
          manageLabel: 'Manage quick bar',
        ),
        textScale: 1.5,
        brightness: Brightness.dark,
      ),
    );
    expect(tester.getSize(find.byType(QuickBarStrip)).height, lessThanOrEqualTo(36));
    await tester.drag(find.byType(SingleChildScrollView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('snippet editor records keys, sets a snippet key and saves both', (tester) async {
    tester.view.physicalSize = const Size(480, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = _container();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: app(const SizedBox(width: 400, height: 560, child: SnippetEditor(null))),
      ),
    );
    expect(find.byKey(const ValueKey('record-key-sequence')), findsNothing, reason: 'text snippets do not record');
    await tester.enterText(find.byType(TextField).first, 'New window');
    await tester.tap(find.text('Keys'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('record-key-sequence')));
    await tester.pump();
    expect(find.text('Recording…'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.tap(find.byKey(const ValueKey('record-key-sequence')));
    await tester.pump();
    final text = tester.widget<TextField>(find.byType(TextField).at(1)).controller!.text;
    expect(text, r'\x02n\r\e[A\e\ex');
    expect(decodeKeySequence(text), [0x02, 0x6e, 0x0d, 0x1b, 0x5b, 0x41, 0x1b, 0x1b, 0x78]);
    expect(find.text('Recording…'), findsNothing);

    Future<void> press(List<LogicalKeyboardKey> modifiers, LogicalKeyboardKey key) async {
      for (final modifier in modifiers) {
        await tester.sendKeyDownEvent(modifier);
      }
      await tester.sendKeyEvent(key);
      for (final modifier in modifiers.reversed) {
        await tester.sendKeyUpEvent(modifier);
      }
      await tester.pump();
    }

    await tester.tap(find.byKey(const ValueKey('snippet-shortcut')));
    await tester.pump();
    await press(const [], LogicalKeyboardKey.keyK);
    expect(find.textContaining('Ctrl, Alt or Meta'), findsOneWidget);
    final palette = ShortcutBinding.parse(AppShortcuts.defaultFor(AppShortcutAction.commandPalette))!;
    await press([
      if (palette.control) LogicalKeyboardKey.controlLeft,
      if (palette.alt) LogicalKeyboardKey.altLeft,
      if (palette.shift) LogicalKeyboardKey.shiftLeft,
      if (palette.meta) LogicalKeyboardKey.metaLeft,
    ], palette.key);
    expect(find.textContaining('an app shortcut'), findsOneWidget);
    await press([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.altLeft], LogicalKeyboardKey.keyK);
    expect(find.text('Ctrl+Alt+K'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = container.read(snippetsProvider).last;
    expect(saved.label, 'New window');
    expect(saved.kind, SnippetKind.keys);
    expect(saved.text, r'\x02n\r\e[A\e\ex');
    expect(_bar(container).shortcuts, {saved.id: 'Ctrl+Alt+K'});
    expect(_bar(container).pinned, isEmpty, reason: 'a key works without pinning');
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('snippets panel pins, reorders and caps the bar at 32', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = _container({
      'quickBar': {
        'visible': true,
        'pinned': <String>[],
        'shortcuts': {'tmux-next': 'Ctrl+Alt+N'},
      },
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: app(const SizedBox(width: 400, height: 600, child: SnippetsPanel())),
      ),
    );
    final next = find.byKey(const ValueKey('tmux-next'));
    final git = find.byKey(const ValueKey('git-status'));
    expect(find.descendant(of: next, matching: find.text('Send')), findsOneWidget);
    expect(find.descendant(of: next, matching: find.text('Insert')), findsNothing);
    expect(find.descendant(of: git, matching: find.text('Insert')), findsOneWidget);
    expect(find.descendant(of: next, matching: find.text('Ctrl+Alt+N')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('pin-git-status')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('pin-tmux-next')));
    await tester.pump();
    expect(_bar(container).pinned, ['git-status', 'tmux-next']);
    expect(tester.getTopLeft(git).dy, lessThan(tester.getTopLeft(next).dy), reason: 'pinned follow bar order');

    await tester.timedDrag(
      find.descendant(of: next, matching: find.byIcon(Icons.drag_indicator)),
      const Offset(0, -120),
      const Duration(milliseconds: 400),
    );
    await tester.pumpAndSettle();
    expect(_bar(container).pinned, ['tmux-next', 'git-status']);

    await tester.tap(find.byKey(const ValueKey('pin-git-status')));
    await tester.pump();
    expect(_bar(container).pinned, ['tmux-next']);

    await container
        .read(settingsProvider.notifier)
        .set(
          SettingKeys.quickBar,
          _bar(container).copyWith(pinned: ['tmux-next', for (var i = 0; i < 31; i++) 'other-$i']),
        );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('pin-git-status')));
    await tester.pump();
    expect(find.text('The quick bar holds up to 32'), findsOneWidget);
    expect(_bar(container).isPinned('git-status'), isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
