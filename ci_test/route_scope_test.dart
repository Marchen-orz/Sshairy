import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/credentials/adapters/secure_store.dart';
import 'package:sshairy/features/credentials/api.dart';
import 'package:sshairy/features/credentials/application/credential_access.dart' show secretStoreProvider;
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/secret.dart' show Secret;

class _MemoryStore implements SecretStore {
  final _values = <SecretRef, Secret>{};

  @override
  Future<Secret?> read(SecretRef ref) async => _values[ref];

  @override
  Future<void> write(SecretRef ref, Secret value) async => _values[ref] = value;

  @override
  Future<void> delete(SecretRef ref) async => _values.remove(ref);
}

void main() {
  test('MCP and Airy revoke only routes using the changed credential or trust endpoint', () async {
    final dir = await Directory.systemTemp.createTemp('route-scope-');
    addTearDown(() => dir.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        ...appOverrides(),
        dataDirProvider.overrideWithValue(dir.path),
        secretStoreProvider.overrideWithValue(_MemoryStore()),
      ],
    );
    addTearDown(container.dispose);
    final hosts = container.read(hostsProvider.notifier);
    final editor = container.read(hostPasswordEditorProvider);
    final routes = container.read(agentConversationRoutesProvider);
    const jump = HostId('jump'), web = HostId('web'), other = HostId('other');
    await hosts.save(const Host(id: jump, label: 'jump', address: 'jump.test', username: 'ops'));
    await hosts.save(const Host(id: web, label: 'web', address: 'web.test', username: 'ops', jumpHostId: jump));
    final first = routes();
    expect(first[web], isNotNull);
    await hosts.save(const Host(id: other, label: 'other', address: 'other.test', username: 'ops'));
    await editor.savePassword(other, const Secret('sample'));
    final added = routes();
    expect(added[web], first[web]);
    expect(added[jump], first[jump]);

    await editor.savePassword(jump, const Secret('sample'));
    final changed = routes();
    expect(changed[web], isNot(added[web]));
    expect(changed[jump], isNot(added[jump]));
    expect(changed[other], added[other]);

    await container.read(hostTrustProvider).forget('jump.test:22');
    final revoked = routes();
    expect(revoked[web], isNot(changed[web]));
    expect(revoked[jump], isNot(changed[jump]));
    expect(revoked[other], changed[other]);
  });
}
