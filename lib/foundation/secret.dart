import 'ids.dart';
import 'known_secrets.dart';

/// Keeps a password or passphrase out of logs and string interpolation; only [reveal] returns the value.
class Secret {
  const Secret(this._value);

  final String _value;

  String reveal() => _value;

  /// Reveals the value to authenticate with it, and remembers it for a while so AI-bound text can withhold it.
  String use() {
    knownSecrets.remember(_value);
    return _value;
  }

  @override
  String toString() => 'Secret(***)';
}

/// Only the credential locations supported by the application can be addressed.
final class SecretRef {
  const SecretRef._(this.storageKey, {this.canRemember = true});

  factory SecretRef.hostPassword(HostId id) => SecretRef._('host/${id.value}/password');
  factory SecretRef.hostPassphrase(HostId id) => SecretRef._('host/${id.value}/passphrase');
  factory SecretRef.hostProxy(HostId id, String identity) =>
      SecretRef._('host/${id.value}/proxy/${Uri.encodeComponent(identity)}');
  factory SecretRef.privateKey(String id) => SecretRef._('key/$id/private', canRemember: false);
  factory SecretRef.keyPassphrase(String id) => SecretRef._('key/$id/passphrase');
  factory SecretRef.translation(String identity) {
    if (identity.trim().isEmpty || identity.length > 2048 || RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(identity)) {
      throw ArgumentError('invalid translation credential identity');
    }
    return SecretRef._('translation/${Uri.encodeComponent(identity)}/apiKey');
  }

  factory SecretRef.ai(String identity) {
    if (identity.trim().isEmpty || identity.length > 4096 || RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(identity)) {
      throw ArgumentError('invalid AI credential identity');
    }
    return SecretRef._('ai/${Uri.encodeComponent(identity)}/apiKey');
  }

  factory SecretRef.mcp(String client) => SecretRef._('mcp/${Uri.encodeComponent(client)}/token', canRemember: false);

  factory SecretRef.linkIdentity() => const SecretRef._('link/identity/ed25519', canRemember: false);

  factory SecretRef.webDavPassword() => const SecretRef._('sync/webdav/password', canRemember: false);

  /// The key derived from the sync passphrase for one vault; the passphrase itself is never stored.
  factory SecretRef.syncKey(String vault) =>
      SecretRef._('sync/vault/${Uri.encodeComponent(vault)}', canRemember: false);

  /// The credential kinds WebDAV sync may carry (docs/WEBDAV_SYNC.md §1); any other key is refused.
  static SecretRef? synced(String storageKey) {
    final parts = storageKey.split('/');
    if (parts.length != 3 || parts[1].isEmpty) return null;
    final [kind, id, field] = parts;
    try {
      final ref = switch ((kind, field)) {
        ('host', 'password') => SecretRef.hostPassword(HostId(id)),
        ('host', 'passphrase') => SecretRef.hostPassphrase(HostId(id)),
        ('key', 'private') => SecretRef.privateKey(id),
        ('key', 'passphrase') => SecretRef.keyPassphrase(id),
        ('ai', 'apiKey') => SecretRef.ai(Uri.decodeComponent(id)),
        ('translation', 'apiKey') => SecretRef.translation(Uri.decodeComponent(id)),
        _ => null,
      };
      return ref?.storageKey == storageKey ? ref : null;
    } on ArgumentError {
      return null;
    }
  }

  final String storageKey;
  final bool canRemember;

  @override
  bool operator ==(Object other) => other is SecretRef && storageKey == other.storageKey;
  @override
  int get hashCode => storageKey.hashCode;
  @override
  String toString() => 'SecretRef($storageKey)';
}
