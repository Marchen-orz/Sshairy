import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/files/adapters/local_fs.dart';
import 'package:sshairy/features/files/application/bookmarks.dart';
import 'package:sshairy/features/link/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/secret.dart';

class _MemoryLinkCredentials implements LinkCredentials {
  Secret? _seed;

  @override
  Future<Secret?> readIdentity() async => _seed;

  @override
  Future<void> saveIdentity(Secret seed) async => _seed = seed;

  @override
  Future<void> clearIdentity() async => _seed = null;
}

class _BookmarkSyncDesktopBridge implements LinkDesktopBridge {
  _BookmarkSyncDesktopBridge(this.bundle, this.passwordHosts);

  final LinkSyncBundle bundle;
  final List<({String id, String label})> passwordHosts;
  final _empty = StreamController<void>.broadcast();

  @override
  List<LinkSessionSummary> listSessions() => const [];

  @override
  Stream<void> get sessionsChanged => _empty.stream;

  @override
  MirrorAttachment? attachMirror(String sessionId, void Function(Uint8List chunk) onOutput, {VoidCallback? onClosed}) =>
      null;

  @override
  List<LinkHostSummary> listHosts() => const [];

  @override
  Stream<void> get hostsChanged => _empty.stream;

  @override
  List<LinkLocalShellSummary> listLocalShells() => const [];

  @override
  Future<ShellChannel> openProxyShell(String hostId, {required int cols, required int rows}) async =>
      throw const LinkException(LinkErrorKind.hostUnavailable);

  @override
  Future<ShellChannel> openProxyLocalShell(String shellId, {required int cols, required int rows}) async =>
      throw const LinkException(LinkErrorKind.hostUnavailable);

  @override
  LinkSyncBundle exportSyncBundle() => bundle;

  @override
  Future<List<({String id, String label})>> listHostsWithSavedPasswords() async => passwordHosts;

  @override
  Future<LinkCredentialBundle> exportOptInCredentials({
    required Set<String> hostIds,
    required Set<String> keyIds,
    bool includeAiKey = false,
  }) async => const LinkCredentialBundle();

  @override
  List<LinkApprovalItem> listApprovals() => const [];

  @override
  Stream<void> get approvalsChanged => _empty.stream;

  @override
  bool decideApproval(String approvalId, bool allowed) => false;

  @override
  LinkAgentSnapshot agentSnapshot() => const LinkAgentSnapshot();

  @override
  Stream<void> get agentChanged => _empty.stream;

  @override
  Future<void> agentSend(String goal) async {}

  @override
  void agentStop() {}

  @override
  void agentResume() {}

  @override
  bool handoffHost(String hostId) => false;

  @override
  Future<bool> connectSession(String sessionId) async => false;

  @override
  Future<LinkSessionSummary?> handoffHostForMirror(String hostId) async => null;

  @override
  Future<LinkSessionSummary?> handoffLocalForMirror(String shellId) async => null;

  @override
  Future<void> receiveClipboard(String text) async {}

  @override
  Future<LinkFsHandle> openFiles(String target, CancellationToken cancel) async =>
      throw const FsError(FsFailure.unsupported);

  void dispose() => unawaited(_empty.close());
}

class _BookmarkSyncMobileBridge implements LinkMobileBridge {
  _BookmarkSyncMobileBridge(this.container);

  final ProviderContainer container;
  LinkSyncBundle? lastBundle;

  @override
  Future<LinkSyncSummary> applySyncBundle(LinkSyncBundle bundle) async {
    lastBundle = bundle;
    final bookmarksSynced = await container
        .read(bookmarksProvider.notifier)
        .mergeSynced(bundle.bookmarks, aliases: bundle.bookmarkAliases);
    return LinkSyncSummary(
      hostsSynced: 0,
      snippetsSynced: bundle.snippets.length,
      knownHostsAdded: bundle.knownHosts.length,
      knownHostsConflicts: 0,
      bookmarksSynced: bookmarksSynced,
    );
  }

  @override
  Future<int> importOptInCredentials(LinkCredentialBundle bundle) async => 0;

  @override
  void openRemoteTerminal({
    required String peerId,
    required String peerName,
    required String remoteId,
    required String title,
    required String targetLabel,
    required bool isMirror,
    bool isLocal = false,
    String? localShellKind,
    required Future<ShellChannel> Function(int cols, int rows) openChannel,
    Future<FileSystem> Function()? files,
  }) {}

  @override
  Future<LinkFsHandle> openFiles() async => LinkFsHandle(const LocalFileSystem(), () async {});
}

Future<void> _waitUntil(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test('LinkSyncBundle round-trips bookmarks and aliases and stays backward-compatible', () {
    final exported = LinkSyncBundle(
      hostsLibrary: const {},
      snippets: const [],
      knownHosts: const {},
      exportedAt: DateTime.utc(2027, 1, 2),
      bookmarks: const {
        'host-a': ['/var/log', '/etc/nginx'],
      },
      bookmarkAliases: const {
        'host-a': {'/var/log': '日志'},
      },
    );

    final json = exported.toJson();
    final decoded = LinkSyncBundle.fromJson(json);
    expect(decoded.bookmarks, exported.bookmarks);
    expect(decoded.bookmarkAliases, exported.bookmarkAliases);

    final legacy = LinkSyncBundle.fromJson({
      'hostsLibrary': const <String, dynamic>{},
      'snippets': const <Map<String, dynamic>>[],
      'knownHosts': const <String, Map<String, String>>{},
      'exportedAt': '2027-01-02T00:00:00.000Z',
    });
    expect(legacy.bookmarks, isEmpty);
    expect(legacy.bookmarkAliases, isEmpty);
    expect(legacy.hasBookmarkAliases, isFalse);

    final cleared = LinkSyncBundle.fromJson(
      LinkSyncBundle(
        hostsLibrary: const {},
        snippets: const [],
        knownHosts: const {},
        exportedAt: DateTime.utc(2027, 1, 2),
        hasBookmarkAliases: true,
      ).toJson(),
    );
    expect(cleared.hasBookmarkAliases, isTrue);
    expect(cleared.bookmarkAliases, isEmpty);
  });

  test('Bookmarks.mergeSynced merges remote folders and aliases safely', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-link-bookmarks-merge-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final localDir = Directory('${dir.path}/local')..createSync();

    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path)]);
    addTearDown(container.dispose);
    container.read(bookmarksProvider);
    final bookmarks = container.read(bookmarksProvider.notifier);

    await bookmarks.add(Bookmarks.local, localDir.path, alias: '本机');
    await bookmarks.add('host-other', '/srv/app', alias: '其他主机');
    await bookmarks.add('host-a', '/existing');

    final first = await bookmarks.mergeSynced(
      {
        Bookmarks.local: ['/should-skip'],
        'host-a': ['/existing', '/var/log', '/opt/data'],
        'host-cap': [for (var i = 0; i < Bookmarks.maxPerHost + 5; i++) '/d/$i'],
      },
      aliases: {
        Bookmarks.local: {'/should-skip': '忽略'},
        'host-a': {'/existing': '已存在别名', '/var/log': '系统日志', '/missing': '不存在'},
      },
    );
    // host-a: /existing (alias added), /var/log (added+alias), /opt/data (added) = 3; host-cap: 50.
    expect(first, 3 + Bookmarks.maxPerHost);
    expect(container.read(bookmarksProvider)[Bookmarks.local], [localDir.path]);
    expect(bookmarks.aliasOf(Bookmarks.local, localDir.path), '本机');
    expect(container.read(bookmarksProvider)['host-other'], ['/srv/app']);
    expect(bookmarks.aliasOf('host-other', '/srv/app'), '其他主机');
    expect(container.read(bookmarksProvider)['host-a'], ['/existing', '/var/log', '/opt/data']);
    expect(bookmarks.aliasOf('host-a', '/existing'), '已存在别名');
    expect(bookmarks.aliasOf('host-a', '/var/log'), '系统日志');
    expect(bookmarks.aliasOf('host-a', '/missing'), isNull);
    expect(container.read(bookmarksProvider)['host-cap']!.length, Bookmarks.maxPerHost);
    expect(bookmarks.hostAliases.containsKey(Bookmarks.local), isFalse);

    // Repeating identical sync is a no-op.
    final second = await bookmarks.mergeSynced(
      const {
        'host-a': ['/existing', '/var/log', '/opt/data'],
      },
      aliases: const {
        'host-a': {'/existing': '已存在别名', '/var/log': '系统日志'},
      },
    );
    expect(second, 0);

    // Updating an existing alias counts as a change.
    final third = await bookmarks.mergeSynced(
      const {},
      aliases: const {
        'host-a': {'/var/log': '新日志别名'},
      },
    );
    expect(third, 1);
    expect(bookmarks.aliasOf('host-a', '/var/log'), '新日志别名');

    // Legacy payload without bookmarkAliases preserves existing aliases.
    final legacyKeep = await bookmarks.mergeSynced(
      const {
        'host-a': ['/var/log'],
      },
      clearMissingAliases: false,
    );
    expect(legacyKeep, 0);
    expect(bookmarks.aliasOf('host-a', '/var/log'), '新日志别名');

    // Explicit bookmarkAliases map clears omitted aliases only for synced entries.
    final fourth = await bookmarks.mergeSynced(
      const {
        'host-a': ['/var/log'],
      },
      aliases: const {},
      clearMissingAliases: true,
    );
    expect(fourth, 1);
    expect(bookmarks.aliasOf('host-a', '/var/log'), isNull);
    expect(bookmarks.aliasOf('host-a', '/existing'), '已存在别名');
  });

  test('pullConfigSync(includePasswords: true) syncs bookmarks and queues password approval on desktop', () async {
    final tempDir = await Directory.systemTemp.createTemp('sshairy_link_bookmarks_e2e_');
    final mobileData = Directory('${tempDir.path}/mobile-data')..createSync();
    final mobileContainer = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(mobileData.path)]);
    mobileContainer.read(bookmarksProvider);

    final desktopBridge = _BookmarkSyncDesktopBridge(
      LinkSyncBundle(
        hostsLibrary: const {},
        snippets: const [],
        knownHosts: const {},
        exportedAt: DateTime.utc(2027, 1, 2),
        bookmarks: const {
          'host-1': ['/root/app', '/etc/nginx'],
        },
        bookmarkAliases: const {
          'host-1': {'/root/app': '应用目录'},
        },
      ),
      const [(id: 'host-1', label: '首尔')],
    );
    final mobileBridge = _BookmarkSyncMobileBridge(mobileContainer);

    final host = LinkHostController(
      credentials: _MemoryLinkCredentials(),
      store: LinkPeerStore('${tempDir.path}/desktop'),
      bridge: desktopBridge,
      enableDiscovery: false,
    );
    final client = LinkClientController(
      credentials: _MemoryLinkCredentials(),
      store: LinkPeerStore('${tempDir.path}/mobile'),
      bridge: mobileBridge,
    );

    addTearDown(() async {
      await client.disconnect();
      client.dispose();
      host.dispose();
      desktopBridge.dispose();
      mobileContainer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    await host.configure(enabled: true, port: 0, discovery: false, deviceName: 'Desktop');
    final pairing = (await host.startPairing())!;
    expect(await client.pair(host: '127.0.0.1', port: host.port, pairingCode: pairing.code), isTrue);

    final id = host.peers.single.deviceId;
    await host.updatePermissions(id, const LinkPeerPermissions(allowSync: false));
    await expectLater(
      client.pullConfigSync(),
      throwsA(isA<LinkException>().having((e) => e.kind, 'kind', LinkErrorKind.permissionDenied)),
    );
    await host.updatePermissions(id, const LinkPeerPermissions());
    final summary = await client.pullConfigSync(includePasswords: true);
    expect(summary.bookmarksSynced, 2);
    expect(summary.awaitingPasswordApproval, isTrue);
    expect(mobileContainer.read(bookmarksProvider)['host-1'], ['/root/app', '/etc/nginx']);
    expect(mobileContainer.read(bookmarksProvider.notifier).aliasOf('host-1', '/root/app'), '应用目录');
    await _waitUntil(() => host.pendingPasswordSync != null);
    expect(host.pendingPasswordSync!.hosts.single.label, '首尔');
  });
}
