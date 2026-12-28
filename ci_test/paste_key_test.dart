import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/credentials/adapters/key_codec.dart';
import 'package:sshairy/features/credentials/adapters/secure_store.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/credentials/application/credential_access.dart' show secretStoreProvider;
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/result.dart';
import 'package:sshairy/foundation/secret.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemorySecrets implements SecretStore {
  final values = <SecretRef, Secret>{};
  @override
  Future<Secret?> read(SecretRef ref) async => values[ref];
  @override
  Future<void> write(SecretRef ref, Secret value) async => values[ref] = value;
  @override
  Future<void> delete(SecretRef ref) async => values.remove(ref);
}

void main() {
  late Directory dir;
  late ProviderContainer container;
  late _MemorySecrets secrets;
  final pem = KeyCodec.generateEd25519();
  const host = Host(
    id: HostId('h'),
    label: 'h',
    address: 'h.example',
    username: 'root',
    auth: AuthKind.key,
    keyPath: '~/id',
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sshairy-paste-key-');
    secrets = _MemorySecrets();
    container = ProviderContainer(
      overrides: [
        dataDirProvider.overrideWithValue(dir.path),
        secretStoreProvider.overrideWithValue(secrets),
        ...appOverrides(),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await dir.delete(recursive: true).then((_) {}, onError: (Object _) {});
  });

  Future<void> show(WidgetTester t, Widget home, {String? clipboard, Size size = const Size(420, 1600)}) async {
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' && clipboard != null ? {'text': clipboard} : null,
    );
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light).copyWith(splashFactory: NoSplash.splashFactory),
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: home),
        ),
      ),
    );
    addTearDown(() => t.pumpWidget(const SizedBox.shrink()));
    await t.pumpAndSettle();
  }

  /// Lets queued writes finish on the real clock until [done] holds.
  Future<void> until(WidgetTester t, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pumpAndSettle();
    expect(done(), isTrue);
  }

  Future<SshKey> import(WidgetTester t) async {
    await t.tap(find.widgetWithText(FilledButton, 'Import key'));
    await until(t, () => find.widgetWithText(FilledButton, 'Import key').evaluate().isEmpty);
    return container.read(keysProvider).single;
  }

  testWidgets('a key pasted in the host form is stored and used by the host', (t) async {
    await t.runAsync(() => container.read(hostsProvider.notifier).save(host));
    await show(t, const HostForm(host: host), clipboard: '\n$pem\n');
    await t.tap(find.byTooltip('Paste key'));
    await t.pumpAndSettle();
    expect(find.text(pem.trim()), findsOneWidget);
    final key = await import(t);
    expect(secrets.values[key.privateRef]!.reveal().trim(), pem.trim());

    await t.tap(find.text('Save'));
    await until(t, () => container.read(hostsProvider.notifier).byId(host.id)!.policy.keyId == key.id);
    expect(container.read(hostsProvider.notifier).byId(host.id)!.policy.keyPath, isNull);
  });

  testWidgets('a key pasted into the path field is imported, never kept as a path', (t) async {
    await t.runAsync(() => container.read(hostsProvider.notifier).save(host));
    // The clipboard may hold something else by now: a keyboard also offers what was copied before.
    await show(t, const HostForm(host: host), clipboard: 'something else');
    final path = find.widgetWithText(TextFormField, 'Private key or file path');
    await t.enterText(path, pem);
    await t.pumpAndSettle();
    expect(t.widget<TextFormField>(path).controller!.text, isEmpty);
    final source = t
        .widget<TextField>(find.widgetWithText(TextField, 'Private key or file path').last)
        .controller!
        .text;
    expect(KeyCodec.inspect(source), KeyCodec.inspect(pem));
    await t.tap(find.text('Cancel').last);
    await t.pumpAndSettle();
    expect(container.read(keysProvider), isEmpty);
  });

  testWidgets('on a phone the form stays at the key and no field takes the focus', (t) async {
    await t.runAsync(() => container.read(hostsProvider.notifier).save(host));
    await show(
      t,
      const HostForm(host: host),
      clipboard: pem,
      size: const Size(400, 860),
    );
    final name = find.widgetWithText(TextFormField, 'Name');
    bool focused() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<TextField>() != null;
    expect(name, findsOneWidget);
    expect(focused(), isTrue);
    await t.ensureVisible(find.byTooltip('Paste key'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Paste key'));
    await t.pumpAndSettle();
    final key = await import(t);
    expect(find.text('${key.label} · ${key.algorithm}').hitTestable(), findsOneWidget);
    expect(focused(), isFalse);
  });

  test('line breaks lost on the way are put back', () {
    final whole = pem.trim();
    for (final text in [
      whole.replaceAll('\n', ''),
      whole.replaceAll('\n', ' '),
      whole.replaceAll('\n', '\n    '),
      'my key:\n$whole\nthanks',
    ]) {
      expect(KeyCodec.inspect(restorePrivateKey(text)), KeyCodec.inspect(pem));
    }
    expect(restorePrivateKey('\n$whole\n'), whole);
    const encrypted =
        '-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00112233445566778899AABBCCDDEEFF\n'
        '\nABCDEF==\n-----END RSA PRIVATE KEY-----';
    expect(restorePrivateKey(encrypted.replaceAll('\n', '')), encrypted);
  });

  test('a key is told from a path', () {
    expect(holdsPrivateKey(pem), isTrue);
    expect(holdsPrivateKey('PuTTY-User-Key-File-3: ssh-ed25519'), isTrue);
    for (final path in ['~/.ssh/id_ed25519', '/storage/emulated/0/Download/PRIVATE KEY.pem', r'C:\keys\id.ppk']) {
      expect(holdsPrivateKey(path), isFalse);
    }
  });

  test('a PuTTY key is refused as unsupported, not looked for as a file', () async {
    final result = await container.read(keysProvider.notifier).import('', 'PuTTY-User-Key-File-3: ssh-ed25519\nx');
    expect((result as Err).error.code, 'keyUnsupported');
  });

  testWidgets('other clipboard text is not filled in', (t) async {
    await t.runAsync(() => container.read(hostsProvider.notifier).save(host));
    await show(t, const HostForm(host: host), clipboard: 'not a key');
    await t.tap(find.byTooltip('Paste key'));
    await t.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, 'Import key'), findsOneWidget);
    expect(find.text('not a key'), findsNothing);
  });

  testWidgets('the sign-in retry dialog takes a pasted key', (t) async {
    late Future<AuthRetryAnswer?> answer;
    await show(
      t,
      Builder(
        builder: (context) => TextButton(
          onPressed: () =>
              answer = DialogPrompts(context)
                  .retryAuth(const AuthRetryRequest(target: 'ops@h', method: AuthRetryMethod.key, canRemember: true)),
          child: const Text('open'),
        ),
      ),
      clipboard: pem,
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Paste key'));
    await t.pumpAndSettle();
    final key = await import(t);
    await t.tap(find.text('Connect'));
    await t.pumpAndSettle();
    final result = await answer;
    expect((result!.keyId, result.keyPath), (key.id, null));
  });
}
