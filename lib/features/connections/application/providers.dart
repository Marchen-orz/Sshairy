import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/diagnostics.dart';
import '../../credentials/api.dart';
import '../../hosts/api.dart';
import '../../settings/api.dart';
import '../adapters/ssh.dart';
import 'connection_manager.dart';
import 'host_trust.dart';
import 'known_hosts_import.dart';

final hostTrustProvider = Provider<HostTrustService>((ref) => HostTrustService(ref.read(dataDirProvider)));

final knownHostsImportProvider = Provider<KnownHostsImport>(
  (ref) => KnownHostsImport(
    ref.read(hostTrustProvider),
    () => [for (final h in ref.read(hostsProvider)) (address: h.address, port: h.port)],
  ),
);

final connectionManagerProvider = Provider<ConnectionManager>((ref) {
  ({Duration timeout, Duration? keepAlive}) options() {
    final s = ref.read(settingsProvider);
    final keepAlive = s.get(SettingKeys.keepAlive);
    return (
      timeout: Duration(seconds: s.get(SettingKeys.connectTimeout)),
      keepAlive: keepAlive == 0 ? null : Duration(seconds: keepAlive),
    );
  }

  late final ConnectionManager manager;
  final dialer = SshDialer(
    ref.read(hostTrustProvider),
    ref.read(connectionCredentialsProvider),
    options,
    (id) => ref.read(keysProvider.notifier).byId(id),
    (route, prompts, cancel) => manager.acquireRoute(route, prompts, cancel: cancel),
    onSaveAuthPolicy: (host, policy) => ref.read(hostsProvider.notifier).updateAuthPolicy(host.id, policy),
  );
  manager = ConnectionManager.routed(
    dialer.dial,
    (id) => ref.read(hostsProvider.notifier).byId(id),
    park: Duration(seconds: ref.read(settingsProvider).get(SettingKeys.idleTtl)),
    securityRevision: () => [ref.read(hostTrustProvider).revision, ref.read(connectionCredentialsProvider).revision],
    diagnostics: ref.read(diagnosticLogProvider),
  );
  ref.listen(settingsProvider.select((s) => s.get(SettingKeys.idleTtl)), (_, v) => manager.park = Duration(seconds: v));
  ref.onDispose(manager.closeAll);
  return manager;
});
