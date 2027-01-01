import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/controls.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/ai/application/configuration.dart';
import 'package:sshairy/features/ai/domain/model_profile.dart';
import 'package:sshairy/features/ai/presentation/ai_settings.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/secret.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _NoKeys implements AiCredentials {
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<bool> has(String identity) async => false;
  @override
  Future<Secret?> read(String identity) async => null;
  @override
  Future<void> save(String identity, Secret value) async => fail('Unexpected credential write');
  @override
  Future<void> clear(String identity) async => fail('Unexpected credential removal');
}

Future<ProviderContainer> _open(WidgetTester tester, {ModelProfile? profile}) async {
  final dir = Directory.systemTemp.createTempSync('sshairy-ai-form-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final scope = ProviderContainer(
    overrides: [
      dataDirProvider.overrideWithValue(dir.path),
      aiCredentialsProvider.overrideWithValue(_NoKeys()),
      systemFontsProvider.overrideWith((_) => []),
      settingsSectionsProvider.overrideWithValue([
        SettingsSection((l) => l.aiConfigTitle, (_) => const AiSettings(), id: SettingsSectionId.ai),
      ]),
    ],
  );
  addTearDown(scope.dispose);
  if (profile != null) {
    await tester.runAsync(() => scope.read(aiConfigurationProvider.notifier).save(enabled: true, profile: profile));
  }
  await tester.binding.setSurfaceSize(const Size(1200, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light, Accent.blue, 14, null, null),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSettingsDialog(context, section: SettingsSectionId.ai),
              child: const Text('Open settings'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open settings'));
  await tester.pumpAndSettle();
  return scope;
}

void main() {
  final endpoint = find.byKey(const ValueKey('ai-config-endpoint'));
  final output = find.byKey(const ValueKey('ai-config-max-output'));

  testWidgets('only the missing model is flagged and all dismiss paths protect the draft', (tester) async {
    final scope = await _open(tester);
    final l = AppLocalizations.of(tester.element(find.byType(AiSettings)));
    await tester.tap(find.text(l.aiConfigEnabled));
    await tester.pumpAndSettle();
    await tester.enterText(endpoint, 'https://example.invalid/v1');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigModelRequired), findsOneWidget);
    expect(find.text(l.aiConfigInvalid), findsOneWidget);
    expect(find.text(l.aiConfigEndpointInvalid), findsNothing);
    expect(find.text(l.aiConfigOutputInvalid), findsNothing);

    await tester.tap(find.byTooltip(l.close).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.keepEditing));
    await tester.pumpAndSettle();
    expect(find.text('https://example.invalid/v1'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.keepEditing));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.discard));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPanel), findsNothing);
    expect(scope.read(aiConfigurationProvider).profile, isNull);
  });

  testWidgets('inline and completion choices sit under their switches', (tester) async {
    final scope = await _open(
      tester,
      profile: ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://example.invalid/v1', model: 'demo'),
    );
    final l = AppLocalizations.of(tester.element(find.byType(AiSettings)));
    Future<void> enable(String key) async {
      final row = find.byKey(ValueKey(key));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    if (!scope.read(aiConfigurationProvider).inlineEnabled) {
      expect(find.text(l.aiTaskSteps), findsNothing);
      await enable('ai-config-inline');
    }
    expect(find.text(l.aiTextStyle), findsOneWidget);
    expect(find.text(l.aiTaskSteps), findsOneWidget);
    if (!scope.read(aiConfigurationProvider).completionEnabled) {
      expect(find.text(l.aiCompletionSensitivity), findsNothing);
      await enable('ai-config-completion');
    }
    final low = find.descendant(
      of: find.byType(AppSegmented<AiCompletionSensitivity>),
      matching: find.text(l.aiReasoningLow),
    );
    await tester.ensureVisible(low);
    await tester.pumpAndSettle();
    await tester.tap(low);
    await tester.pumpAndSettle();
    // The setting changes once its file is written.
    AiCompletionSensitivity saved() => scope.read(settingsProvider).get(SettingKeys.aiCompletionSensitivity);
    for (var i = 0; i < 40 && saved() != AiCompletionSensitivity.low; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(saved(), AiCompletionSensitivity.low);
    expect(tester.takeException(), isNull);
  });

  testWidgets('endpoint and token errors stay local, reverting to valid settings closes without a prompt', (
    tester,
  ) async {
    final saved = ModelProfile(
      protocol: ModelProtocol.openai,
      endpoint: 'https://example.invalid/v1',
      model: 'demo',
      contextWindow: 8192,
    );
    final scope = await _open(tester, profile: saved);
    final l = AppLocalizations.of(tester.element(find.byType(AiSettings)));
    await tester.tap(find.byKey(const ValueKey('ai-supplier-edit-0')));
    await tester.pumpAndSettle();
    await tester.enterText(endpoint, 'bad url');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigEndpointInvalid), findsOneWidget);
    expect(find.text(l.aiConfigModelRequired), findsNothing);
    await tester.enterText(endpoint, saved.endpoint);
    await tester.ensureVisible(output);
    await tester.enterText(output, '0');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigEndpointInvalid), findsNothing);
    expect(find.text(l.aiConfigOutputInvalid), findsOneWidget);
    await tester.enterText(output, '8192');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigOutputTooLarge), findsOneWidget);
    expect(find.text(l.aiConfigContextInvalid), findsNothing);
    await tester.enterText(output, '4096');
    final context = find.byKey(const ValueKey('ai-config-context-custom'));
    await tester.enterText(context, '100');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigContextInvalid), findsOneWidget);
    expect(find.text(l.aiConfigOutputTooLarge), findsNothing);
    await tester.enterText(context, '8192');
    await tester.pumpAndSettle();
    expect(find.text(l.aiConfigInvalid), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ai-supplier-cancel')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l.close).first);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPanel), findsNothing);
    expect(scope.read(aiConfigurationProvider).profile!.toJson(), saved.toJson());
  });
}
