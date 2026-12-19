import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/sync_local.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/credentials/adapters/secure_store.dart';
import 'package:sshairy/features/credentials/application/credential_access.dart' show secretStoreProvider;
import 'package:sshairy/features/sync/api.dart';
import 'package:sshairy/features/ai/adapters/model_provider.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/ai/domain/model_catalog.dart';
import 'package:sshairy/features/ai/presentation/model_picker.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/secret.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _Store extends SecretStore {
  final values = <SecretRef, Secret>{};
  @override
  Future<Secret?> read(SecretRef ref) async => values[ref];
  @override
  Future<void> write(SecretRef ref, Secret value) async => values[ref] = value;
  @override
  Future<void> delete(SecretRef ref) async => values.remove(ref);
}

class _Keys implements AiCredentials {
  final values = <String, Secret>{};
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<void> clear(String identity) async => values.remove(identity);
  @override
  Future<bool> has(String identity) async => values.containsKey(identity);
  @override
  Future<Secret?> read(String identity) async => values[identity];
  @override
  Future<void> save(String identity, Secret value) async => values[identity] = value;
}

class _Catalog implements ModelCatalog {
  final calls = <(String, String?, bool)>[];
  @override
  Future<List<String>> list({
    required ModelProtocol protocol,
    required String endpoint,
    required CancellationToken cancel,
    String? credentialIdentity,
    Secret? draftKey,
  }) async {
    calls.add((endpoint, credentialIdentity, draftKey != null));
    return ['shared', Uri.parse(endpoint).host];
  }

  @override
  void cancelAll() {}
  @override
  void close() {}
}

void main() {
  final a = ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://a.invalid', model: 'shared');
  final b = ModelProfile(protocol: ModelProtocol.responses, endpoint: 'https://b.invalid', model: 'shared');
  final directory = AiProviders([AiSupplier(a, 'Alpha'), AiSupplier(b, 'Beta')], inline: 1, review: 1);
  late Directory dir;
  late _Keys keys;
  late _Catalog catalog;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sshairy-providers-');
    keys = _Keys();
    catalog = _Catalog();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  ProviderContainer open() {
    final scope = ProviderContainer(
      overrides: [
        dataDirProvider.overrideWithValue(dir.path),
        aiCredentialsProvider.overrideWithValue(keys),
        aiModelCatalogProvider.overrideWithValue(catalog),
      ],
    );
    addTearDown(scope.dispose);
    return scope;
  }

  test('same model IDs route each role, credential and persisted composer pick independently', () async {
    final scope = open();
    final controller = scope.read(aiConfigurationProvider.notifier);
    await controller.save(
      enabled: true,
      profile: a,
      providers: directory,
      inlineModel: 'small',
      reviewModel: 'judge',
      completionModel: 'quick',
    );
    final config = scope.read(aiConfigurationProvider);
    expect(config.profileForReview!.identity, b.withModel('judge').identity);
    expect(config.profileForInline!.identity, b.withModel('small').identity);
    expect(config.profileForCompletion!.identity, a.withModel('quick').identity);
    keys.values[a.identity] = const Secret('synthetic-first');
    keys.values[b.identity] = const Secret('synthetic-second');
    final model = scope.read(aiModelProvider) as HttpModelProvider;
    expect(await model.readKey(config.profileForInline!.identity), same(keys.values[b.identity]));
    expect(await model.readKey(config.profileForCompletion!.identity), same(keys.values[a.identity]));
    final selected = scope.read(selectedAgentModelProvider.notifier);
    selected.select('shared', service: a);
    expect(scope.read(effectiveAgentProfileProvider)!.identity, a.identity);
    selected.select('shared', service: b);
    expect(scope.read(effectiveAgentProfileProvider)!.identity, b.identity);
    await scope.read(settingsProvider.notifier).saved;
    final reopened = open();
    expect(reopened.read(effectiveAgentProfileProvider)!.identity, b.identity);
    expect(reopened.read(aiConfigurationProvider).profile!.identity, a.identity);
    expect(reopened.read(aiConfigurationProvider).providers!.items.last.name, 'Beta');
    await controller.save(enabled: true, profile: a, providers: AiProviders([AiSupplier(a)]));
    expect(scope.read(effectiveAgentProfileProvider)!.identity, a.identity);
  });

  test('sync preserves both suppliers, including their credentials only when requested', () async {
    final secrets = _Store();
    final scope = ProviderContainer(
      overrides: [dataDirProvider.overrideWithValue(dir.path), secretStoreProvider.overrideWithValue(secrets)],
    );
    addTearDown(scope.dispose);
    final local = scope.read(Provider((ref) => AppSyncLocal(ref)));
    final empty = await local.export(credentials: true);
    final controller = scope.read(aiConfigurationProvider.notifier);
    await controller.save(enabled: true, profile: a, providers: directory, inlineModel: 'small');
    secrets.values[SecretRef.ai(a.identity)] = const Secret('synthetic-a');
    secrets.values[SecretRef.ai(b.identity)] = const Secret('synthetic-b');
    final plain = await local.export(credentials: false);
    expect(plain[SyncSection.credentials], isEmpty);
    expect(jsonEncode(plain[SyncSection.ai]), isNot(contains('synthetic-')));
    final backup = await local.export(credentials: true);
    expect(backup[SyncSection.credentials][SecretRef.ai(a.identity).storageKey], 'synthetic-a');
    expect(backup[SyncSection.credentials][SecretRef.ai(b.identity).storageKey], 'synthetic-b');
    final incoming = SyncContent.fromJson(backup.toJson());
    local.validate(incoming);
    local.validateRemote(empty, incoming);
    await controller.save(enabled: false, profile: null);
    secrets.values.clear();
    await local.apply(empty, incoming, credentials: true);
    expect(scope.read(aiConfigurationProvider).profileForInline!.identity, b.withModel('small').identity);
    expect(secrets.values[SecretRef.ai(b.identity)]!.reveal(), 'synthetic-b');
  });

  test('rejects ambiguous services, missing role owners and secret fields', () {
    expect(() => AiProviders([AiSupplier(a), AiSupplier(a.withModel('different'))]), throwsFormatException);
    expect(() => AiProviders.decode({...directory.toJson(), 'inline': 3}, a), throwsFormatException);
    expect(() => AiProviders.decode({...directory.toJson(), 'apiKey': 'invalid'}, a), throwsFormatException);
  });

  testWidgets('compact picker switches providers in a narrow window without changing the choice on browse', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 550));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    (int, String)? result;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: open(),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: AiModelPicker(
                compact: true,
                directory: directory,
                protocol: a.protocol,
                endpoint: a.endpoint,
                credentialIdentity: a.identity,
                value: a.model,
                onChanged: (_) => fail('missing provider'),
                onPicked: (index, model) => result = (index, model),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-model-supplier')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Beta').last);
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(catalog.calls.last, (b.endpoint, b.identity, false));
    await tester.tap(find.byKey(const ValueKey('ai-model-option-shared')));
    await tester.pumpAndSettle();
    expect(result, (1, 'shared'));
  });

  testWidgets('add a provider to legacy settings, browse, assign and release a role, then remove it', (tester) async {
    final file = File('${dir.path}/ai.json');
    file.writeAsStringSync(jsonEncode({'schemaVersion': 2, 'revision': 1, 'enabled': true, 'profile': a.toJson()}));
    keys.values[a.identity] = const Secret('synthetic-first');
    final scope = open();
    final controller = scope.read(aiConfigurationProvider.notifier);
    AiConfiguration config() => scope.read(aiConfigurationProvider);
    Finder field(String name) => find.byKey(ValueKey('ai-$name'));
    Future<void> click(String name) async {
      await tester.ensureVisible(field(name));
      await tester.pumpAndSettle();
      await tester.tap(field(name));
      await tester.pumpAndSettle();
    }

    Future<void> flush() async {
      var done = false;
      await tester.pump(const Duration(milliseconds: 600));
      controller.saved.then((_) => done = true);
      for (var i = 0; !done && i < 200; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done, isTrue);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: SingleChildScrollView(child: AiSettings())),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(catalog.calls, isEmpty);
    await click('supplier-add');
    await tester.enterText(field('supplier-name'), 'Discard me');
    await click('supplier-cancel');
    expect(tester.widget<TextFormField>(field('supplier-name')).controller!.text, isEmpty);
    expect(config().directory!.items, hasLength(1));
    await click('supplier-add');
    await tester.enterText(field('supplier-name'), 'Beta');
    await tester.enterText(field('config-endpoint'), 'https://a.invalid/v1/');
    await tester.pump();
    expect(tester.widget<AiModelPicker>(field('supplier-model')).onChanged, isNull);
    await tester.enterText(field('config-endpoint'), b.endpoint);
    await tester.pump();
    await tester.enterText(field('config-key'), 'synthetic-second');
    await tester.pump();
    await click('supplier-model');
    await click('model-option-shared');
    expect(catalog.calls.single, (b.endpoint, null, true));
    await click('supplier-save');
    await flush();
    expect(config().profile!.identity, a.identity);
    final second = config().providers!.items.last.profile;
    expect(keys.values[second.identity]!.reveal(), 'synthetic-second');
    await click('supplier-edit');
    await tester.enterText(field('supplier-name'), 'Beta renamed');
    await flush();
    expect(config().providers!.items.last.name, 'Beta renamed');
    await click('supplier-edit');
    expect(file.readAsStringSync(), isNot(contains('synthetic-')));
    await click('config-inline-model');
    expect(catalog.calls.last, (a.endpoint, a.identity, false));
    await click('supplier-option-1');
    expect(catalog.calls.last, (second.endpoint, second.identity, false));
    expect(field('model-option-a.invalid'), findsNothing);
    expect(config().profileForInline!.identity, a.identity);
    await click('model-option-shared');
    await flush();
    expect(config().profileForInline!.identity, second.identity);
    await click('supplier-delete');
    expect(find.textContaining('in use'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await click('config-inline-model');
    await click('supplier-option-0');
    await click('model-option-shared');
    await flush();
    await click('config-model');
    await click('supplier-option-1');
    await click('model-option-shared');
    await flush();
    expect(config().profile!.identity, second.identity);
    expect(config().profileForInline!.identity, a.identity);
    expect(config().profileForCompletion!.identity, a.identity);
    await click('config-model');
    await click('supplier-option-0');
    await click('model-option-shared');
    await flush();
    expect(config().profile!.identity, a.identity);
    await click('supplier-select');
    await tester.tap(find.text('Beta renamed').last);
    await tester.pumpAndSettle();
    await click('supplier-delete');
    await tester.tap(find.text('Delete'));
    await flush();
    expect(config().directory!.items, hasLength(1));
    expect(keys.values.keys, [a.identity]);
    await click('supplier-delete');
    await tester.tap(find.text('Delete'));
    await flush();
    expect(config().enabled, isFalse);
    expect(config().directory, isNull);
    expect(keys.values, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
