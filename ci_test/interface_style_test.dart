import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/popup.dart';
import 'package:sshairy/design/style_preview.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/features/settings/application/style_intro.dart';
import 'package:sshairy/features/settings/presentation/style_intro.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemoryIntroStore implements StyleIntroStore {
  var shown = false;

  @override
  bool load() => shown;

  @override
  Future<void> markShown() async => shown = true;
}

/// Interface styles (docs/UI.md §2, §5): the setting, icon swap, layered tokens and the one-time intro.
void main() {
  tearDown(() => AppIcons.style = InterfaceStyle.clear);

  group('setting', () {
    test('defaults to Clear and round-trips Cumulus', () {
      expect(const Settings().interfaceStyle, InterfaceStyle.clear);
      final settings = Settings.fromJson({'interfaceStyle': 'cumulus'});
      expect(settings.interfaceStyle, InterfaceStyle.cumulus);
      expect(settings.toJson()['interfaceStyle'], 'cumulus');
    });

    test('a style from a newer build reads as Clear and is kept verbatim', () {
      final settings = Settings.fromJson({'interfaceStyle': 'nimbus'});
      expect(settings.interfaceStyle, InterfaceStyle.clear);
      expect(settings.toJson()['interfaceStyle'], 'nimbus');
    });
  });

  group('icons', () {
    test('mapped icons swap to Lucide in Cumulus and back', () {
      expect(AppIcons.close.fontFamily, 'MaterialIcons');
      expect(AppIcons.close, Icons.close);
      AppIcons.style = InterfaceStyle.cumulus;
      expect(AppIcons.close.fontFamily, 'Lucide');
      expect(AppIcons.close.codePoint, isNot(Icons.close.codePoint));
      expect(AppIcons.arrow_back.matchTextDirection, isTrue);
      AppIcons.style = InterfaceStyle.clear;
      expect(AppIcons.close, Icons.close);
    });

    test('glyphs without a Lucide counterpart keep Material', () {
      AppIcons.style = InterfaceStyle.cumulus;
      expect(AppIcons.circle, Icons.circle);
      expect(AppIcons.radio_button_checked, Icons.radio_button_checked);
    });
  });

  group('tokens', () {
    test('only Cumulus is layered, for every theme and brightness', () {
      for (final accent in Accent.values) {
        for (final brightness in Brightness.values) {
          final clear = buildTheme(brightness, accent).extension<StyleTokens>()!;
          final cumulus = buildTheme(
            brightness,
            accent,
            AppFonts.uiSize,
            null,
            null,
            InterfaceStyle.cumulus,
          ).extension<StyleTokens>()!;
          expect(clear.layered, isFalse);
          expect(clear.shadows(), isEmpty);
          expect(cumulus.layered, isTrue);
          expect(cumulus.shadows(), hasLength(2));
          // The canvas sits a touch deeper than the cards so they read as raised.
          expect(cumulus.canvas.computeLuminance(), lessThanOrEqualTo(cumulus.raisedFill.first.computeLuminance()));
        }
      }
    });

    final brightness = ValueVariant<Brightness>(Brightness.values.toSet());
    testWidgets('list hover and selection stay distinct without shadow or layout shift', (tester) async {
      Future<void> show(InterfaceStyle style, {bool selected = false, bool enabled = true}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(brightness.currentValue!, Accent.blue, AppFonts.uiSize, null, null, style),
            home: Center(
              child: PopupRow(selected: selected, onTap: enabled ? () {} : null, child: const Text('Folder')),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final bevel = find.byType(RaisedSurface);
      await show(InterfaceStyle.cumulus);
      final label = find.text('Folder');
      final bounds = tester.getRect(label);
      expect(bevel, findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(bounds.center);
      await tester.pumpAndSettle();
      final hovered = tester.widget<RaisedSurface>(bevel);
      expect(hovered.shadows, isEmpty);
      final visibleTint = contains(isA<Color>().having((color) => color.a, 'alpha', greaterThan(0)));
      expect(hovered.fill, visibleTint);
      expect(hovered.ring, everyElement(Colors.transparent));
      expect(tester.getRect(label), bounds);
      await show(InterfaceStyle.cumulus, selected: true);
      final selectedHovered = tester.widget<RaisedSurface>(bevel);
      expect(selectedHovered.fill, visibleTint);
      expect(selectedHovered.fill, isNot(equals(hovered.fill)));
      expect(selectedHovered.ring, visibleTint);
      expect(selectedHovered.shadows, isEmpty);
      expect(tester.getRect(label), bounds);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      final selected = tester.widget<RaisedSurface>(bevel);
      expect(selected.shadows, isEmpty);
      expect(selected.ring, visibleTint);
      expect(selected.fill, visibleTint);
      expect(selected.fill, isNot(equals(hovered.fill)));
      expect(selected.fill, isNot(equals(selectedHovered.fill)));
      expect(tester.getRect(label), bounds);
      await show(InterfaceStyle.cumulus);
      expect(bevel, findsNothing);
      await show(InterfaceStyle.cumulus, enabled: false);
      await mouse.moveTo(bounds.center);
      await tester.pumpAndSettle();
      expect(bevel, findsNothing);
      await show(InterfaceStyle.clear, selected: true);
      expect(bevel, findsNothing);
      expect(tester.getRect(label), bounds);
    }, variant: brightness);

    testWidgets('a raised surface is flat and bordered in Clear, bevelled with shadows in Cumulus', (tester) async {
      Future<BoxDecoration> outer(InterfaceStyle style) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light, Accent.blue, AppFonts.uiSize, null, null, style),
            home: const Center(child: RaisedSurface(key: Key('s'), width: 80, height: 40)),
          ),
        );
        await tester.pumpAndSettle(); // MaterialApp animates between themes.
        final box = tester.widget<Container>(
          find.descendant(of: find.byKey(const Key('s')), matching: find.byType(Container)).first,
        );
        return box.decoration! as BoxDecoration;
      }

      final flat = await outer(InterfaceStyle.clear);
      expect(flat.border, isNotNull);
      expect(flat.boxShadow, isNull);
      final raised = await outer(InterfaceStyle.cumulus);
      expect(raised.gradient, isA<LinearGradient>());
      expect(raised.boxShadow, hasLength(2));
    });
  });

  group('intro', () {
    late Directory dir;
    late _MemoryIntroStore store;
    late ProviderContainer container;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('sshairy-style-');
      store = _MemoryIntroStore();
      container = ProviderContainer(
        overrides: [dataDirProvider.overrideWithValue(dir.path), styleIntroStoreProvider.overrideWithValue(store)],
      );
      // Outside any widget test's fake clock, so the settings file's futures settle in tearDown.
      container.read(settingsProvider);
    });

    tearDown(() async {
      await container.read(settingsProvider.notifier).saved;
      container.dispose();
      dir.deleteSync(recursive: true);
    });

    test('appears at once, or as soon as nothing is in the way', () {
      final intro = container.read(styleIntroProvider.notifier);
      intro.offer(canShow: false);
      expect(container.read(styleIntroProvider).visible, isFalse);
      intro.offer(canShow: true);
      expect(container.read(styleIntroProvider).visible, isTrue);
      expect(store.shown, isFalse);
    });

    test('trying Cumulus switches the style and never shows again', () async {
      final intro = container.read(styleIntroProvider.notifier);
      intro.offer(canShow: true);
      await intro.tryCumulus();
      expect(container.read(settingsProvider).interfaceStyle, InterfaceStyle.cumulus);
      expect(container.read(styleIntroProvider).answered, isTrue);
      expect(store.shown, isTrue);
    });

    test('keeping the current style only closes it, for good', () async {
      final intro = container.read(styleIntroProvider.notifier);
      intro.offer(canShow: true);
      await intro.keep();
      expect(container.read(settingsProvider).interfaceStyle, InterfaceStyle.clear);
      expect(store.shown, isTrue);
      intro.offer(canShow: true);
      expect(container.read(styleIntroProvider).visible, isFalse);
    });

    test('someone already on Cumulus is never shown the card', () async {
      await container.read(settingsProvider.notifier).set(SettingKeys.interfaceStyle, InterfaceStyle.cumulus);
      container.read(styleIntroProvider.notifier).offer(canShow: true);
      expect(container.read(styleIntroProvider).visible, isFalse);
      expect(store.shown, isTrue);
    });

    testWidgets('the host floats the card right after the first frame of the updated app', (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const StyleIntroHost(child: SizedBox.expand()),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.byType(StyleIntroCard), findsOneWidget);
    });

    testWidgets('the card shows both styles and its two answers', (tester) async {
      var tried = 0, kept = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 380,
                child: StyleIntroCard(onTry: () => tried++, onKeep: () => kept++),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(StylePreview), findsNWidgets(2));
      expect(find.text('晴空'), findsOneWidget);
      expect(find.text('积云'), findsOneWidget);
      await tester.tap(find.text('试试积云'));
      await tester.tap(find.text('保持现状'));
      expect((tried, kept), (1, 1));
    });
  });
}
