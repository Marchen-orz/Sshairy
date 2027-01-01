import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/link_bridge.dart';
import 'package:sshairy/design/controls.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/files/api.dart';
import 'package:sshairy/features/link/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/secret.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemoryLinkCredentials implements LinkCredentials {
  Secret? _seed;

  @override
  Future<Secret?> readIdentity() async => _seed;

  @override
  Future<void> saveIdentity(Secret seed) async => _seed = seed;

  @override
  Future<void> clearIdentity() async => _seed = null;
}

/// The accepting computer. Anything but files being asked of it fails the test.
class _FilesOnlyBridge extends Fake implements LinkDesktopBridge {
  @override
  Stream<void> get sessionsChanged => const Stream.empty();
  @override
  Stream<void> get hostsChanged => const Stream.empty();
  @override
  Stream<void> get approvalsChanged => const Stream.empty();
  @override
  Stream<void> get agentChanged => const Stream.empty();
  @override
  Future<LinkFsHandle> openFiles(String target, CancellationToken cancel) async =>
      LinkFsHandle(localFiles, localFiles.close);
}

ProviderContainer _computer(Directory dir) => ProviderContainer(
  overrides: [
    dataDirProvider.overrideWithValue(dir.path),
    linkCredentialsProvider.overrideWithValue(_MemoryLinkCredentials()),
    linkDesktopBridgeProvider.overrideWithValue(_FilesOnlyBridge()),
    linkMobileBridgeProvider.overrideWith((ref) => AppLinkMobileBridge(ref)),
    fileLocationsProvider.overrideWith(linkFileLocations),
  ],
);

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test('two computers pair for files only and copy both ways once each side allows it', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final dirA = Directory.systemTemp.createTempSync('sshairy-link-a-');
    final dirB = Directory.systemTemp.createTempSync('sshairy-link-b-');
    final a = _computer(dirA), b = _computer(dirB);
    addTearDown(() async {
      await b.read(linkClientControllerProvider).disconnect();
      a.dispose();
      b.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      dirA.deleteSync(recursive: true);
      dirB.deleteSync(recursive: true);
    });
    a.listen(fileLocationsProvider, (_, _) {});
    b.listen(fileLocationsProvider, (_, _) {});
    List<FileLocation> places(ProviderContainer c) => c.read(fileLocationsProvider);

    await b.read(settingsProvider.notifier).patch({SettingKeys.linkDeviceName.key: 'Office PC'});
    final host = a.read(linkHostControllerProvider);
    await host.configure(enabled: true, port: 0, discovery: false, deviceName: 'Home PC');
    final client = b.read(linkClientControllerProvider);
    final offer = (await host.startPairing())!;
    expect(await client.pair(host: '127.0.0.1', port: host.port, pairingCode: offer.code), isTrue);

    final peer = host.peers.single;
    expect((peer.name, peer.computer), ('Office PC', true));
    expect(peer.permissions.toJson().values, everyElement(isFalse));
    final stored = LinkPeerStore(dirA.path).load().single;
    expect(stored.computer, isTrue);
    expect(stored.permissions.toJson(), peer.permissions.toJson());
    expect(places(a), isEmpty);
    expect(places(b), isEmpty);

    // The accepting side allows files: the connecting side reads and writes there.
    await host.updatePermissions(peer.deviceId, peer.permissions.copyWith(allowFiles: true));
    await _until(() => places(b).isNotEmpty);
    expect((places(b).single.label, places(b).single.kind), ('Home PC', FileLocationKind.computer));
    final onA = await places(b).single.open();
    final sent = onA.style.join(dirA.path, 'from-b.bin');
    final payload = Uint8List.fromList(List.generate(300000, (i) => i % 251));
    await onA.create(sent, Stream.value(payload));
    expect(File(sent).readAsBytesSync(), payload);
    expect((await onA.read(sent).expand((c) => c).toList()), payload);

    // The connecting side shares too: the accepting side sees it.
    expect(places(a), isEmpty);
    await client.sharePhoneFiles(true, client.filesBinding!);
    await _until(() => places(a).isNotEmpty);
    expect((places(a).single.label, places(a).single.kind), ('Office PC', FileLocationKind.computer));
    final onB = await places(a).single.open();
    final got = onB.style.join(dirB.path, 'from-a.txt');
    await onB.create(got, Stream.value(utf8.encode('hello')));
    expect(File(got).readAsStringSync(), 'hello');

    // Withdrawing the permission cuts the open folder off.
    await host.updatePermissions(peer.deviceId, peer.permissions);
    await _until(() => places(b).isEmpty);
    await expectLater(onA.stat(sent), throwsA(isA<FsError>()));

    await client.disconnect();
    await _until(() => places(a).isEmpty);
  });

  testWidgets('a paired computer offers only the files permission; saved computers can be connected', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-link-ui-');
    LinkPeer peer(String id, {bool computer = false}) => LinkPeer(
      deviceId: id,
      name: id,
      publicKey: 'key',
      pairedAt: DateTime.utc(2026),
      lastAddress: '192.0.2.1',
      lastPort: 47827,
      computer: computer,
      permissions: computer ? LinkPeerPermissions.computer : const LinkPeerPermissions(),
    );
    await tester.runAsync(() async {
      await LinkPeerStore(dir.path).save([peer('Laptop', computer: true)]);
      await LinkPeerStore('${dir.path}/link_client').save([peer('Workstation')]);
    });
    final container = _computer(dir);
    addTearDown(() {
      container.dispose();
      dir.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          theme: buildTheme(Brightness.light, Accent.blue),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: Center(
              child: SizedBox(width: WorkspaceSize.flyoutWide - 40, height: 580, child: LinkSettings()),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Laptop'), findsOneWidget);
    expect(find.byType(AppToggleChip), findsOneWidget);
    expect(find.widgetWithText(AppToggleChip, 'Files'), findsOneWidget);
    expect(find.text('Workstation'), findsOneWidget);
    expect(find.byKey(const ValueKey('link-connect-Workstation')), findsOneWidget);
    expect(find.byKey(const ValueKey('link-scan-lan')), findsOneWidget);
  });
}
