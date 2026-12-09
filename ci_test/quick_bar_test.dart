import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/side_drawer.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/features/snippets/application/snippets.dart';
import 'package:sshairy/features/snippets/domain/key_sequence.dart';
import 'package:sshairy/features/snippets/domain/snippet.dart';
import 'package:sshairy/features/snippets/presentation/quick_bar.dart';
import 'package:sshairy/features/snippets/presentation/quick_bar_manager.dart';
import 'package:sshairy/features/snippets/presentation/snippets_panel.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/result.dart';
import 'package:sshairy/foundation/shortcuts.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemorySettingsNotifier extends SettingsNotifier {
  @override
  Settings build() => Settings.fromJson({});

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
    Snippet(id: 'tmux-next', label: 'Next window', text: r'\x02n'),
    Snippet(id: 'tmux-prev', label: 'Previous window', text: r'\x02p'),
  ];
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

void main() {
  test('quick bar configuration round trips and rejects duplicate entries or unusable bindings', () {
    final raw = <String, Object?>{
      'visible': false,
      'items': [
        {'snippetId': 'tmux-next', 'sendMode': 'sequence', 'shortcut': 'Ctrl+Alt+N'},
        {'snippetId': 'literal', 'sendMode': 'text'},
      ],
    };
    final settings = Settings.fromJson({'quickBar': raw});
    final bar = settings.get(SettingKeys.quickBar);
    expect(bar.visible, isFalse);
    expect(bar.items.map((item) => item.snippetId), ['tmux-next', 'literal']);
    expect(settings.toJson()['quickBar'], raw);
    expect(SettingKeys.quickBar.agentExposed, isFalse);
    expect(
      SettingKeys.quickBar.accepts({
        'visible': true,
        'items': [
          {'snippetId': 'x'},
          {'snippetId': 'x'},
        ],
      }),
      isFalse,
    );
    expect(
      SettingKeys.quickBar.accepts({
        'visible': true,
        'items': [
          {'snippetId': 'x', 'shortcut': 'N'},
        ],
      }),
      isFalse,
    );
    expect(
      SettingKeys.quickBar.accepts({
        'visible': true,
        'items': [
          {'snippetId': 'x', 'sendMode': 'future'},
        ],
      }),
      isFalse,
    );
    expect(
      SettingKeys.quickBar.accepts({
        'visible': true,
        'items': [
          {'snippetId': 'x', 'shortcut': 'Ctrl+Alt+K'},
          {'snippetId': 'y', 'shortcut': 'Alt+Control+K'},
        ],
      }),
      isFalse,
    );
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
    final config = QuickBarConfig.fromJson({
      'visible': false,
      'items': [
        {'snippetId': 'tmux-next', 'sendMode': 'sequence', 'shortcut': 'Ctrl+Alt+N'},
      ],
    });
    final initial = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    final notifier = initial.read(settingsProvider.notifier);
    final defaultConflict = QuickBarConfig.fromJson({
      'visible': true,
      'items': [
        {
          'snippetId': 'conflict',
          'sendMode': 'sequence',
          'shortcut': AppShortcuts.defaultFor(AppShortcutAction.commandPalette),
        },
      ],
    });
    await expectLater(notifier.set(SettingKeys.quickBar, defaultConflict), throwsArgumentError);
    expect(initial.read(settingsProvider).get(SettingKeys.quickBar).items, isEmpty);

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
    // A later release may give a built-in action the key a quick bar item already uses.
    File('${dir.path}/settings.json').writeAsStringSync(
      jsonEncode({
        'quickBar': {
          'visible': true,
          'items': [
            {'snippetId': 'conflict', 'shortcut': AppShortcuts.defaultFor(AppShortcutAction.commandPalette)},
          ],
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

  test('unknown quick bar data is preserved until explicitly replaced', () {
    final raw = {'future': 'keep this'};
    final settings = Settings.fromJson({'quickBar': raw, 'themeMode': 'dark'});
    expect(settings.get(SettingKeys.quickBar).items, isEmpty);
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

  testWidgets('snippet editor records key presses as readable escapes', (tester) async {
    tester.view.physicalSize = const Size(480, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(overrides: [snippetsProvider.overrideWith(_MemorySnippets.new)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: app(const SizedBox(width: 400, height: 520, child: SnippetEditor(null, keySequence: true))),
      ),
    );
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
    expect(tester.takeException(), isNull);
  });

  testWidgets('manager records a key, saves on Save and discards removal on Cancel', (tester) async {
    final container = ProviderContainer(
      overrides: [
        settingsProvider.overrideWith(_MemorySettingsNotifier.new),
        snippetsProvider.overrideWith(_MemorySnippets.new),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: app(
          Builder(
            builder: (context) => Center(
              child: IconButton(
                key: const ValueKey('open-quick-bar-manager'),
                onPressed: () => showSideDrawer<void>(context, (_) => const QuickBarManager()),
                icon: const Icon(Icons.tune),
              ),
            ),
          ),
        ),
      ),
    );

    Future<void> addSavedSnippet(String label) async {
      await tester.tap(find.text('Add saved snippet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byKey(const ValueKey('open-quick-bar-manager')));
    await tester.pumpAndSettle();
    await addSavedSnippet('Next window');
    await addSavedSnippet('Previous window');
    final nextRow = find.byKey(const ValueKey('tmux-next'));
    await tester.tap(find.descendant(of: nextRow, matching: find.text('Keys')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: nextRow, matching: find.text('Set key')));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.text('Ctrl+K'), findsOneWidget);
    await tester.timedDrag(
      find.descendant(of: nextRow, matching: find.byIcon(Icons.drag_indicator)),
      const Offset(0, 120),
      const Duration(milliseconds: 400),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = container.read(settingsProvider).get(SettingKeys.quickBar);
    expect(saved.items.map((item) => item.snippetId), ['tmux-prev', 'tmux-next']);
    expect(saved.items.last.shortcut, 'Ctrl+K');
    expect(saved.items.last.sendMode, QuickBarSendMode.sequence);

    await tester.tap(find.byKey(const ValueKey('open-quick-bar-manager')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove from quick bar').first);
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).get(SettingKeys.quickBar).items.map((item) => item.snippetId), [
      'tmux-prev',
      'tmux-next',
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
