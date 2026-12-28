import '../../../foundation/secret.dart';

enum KeySource { imported, generated }

final _pem = RegExp(r'-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----([\s\S]*?)-----END \1-----');

/// What an encrypted PKCS#1 or SEC1 key carries before its data. The IV's length tells where it ends once the line
/// breaks are gone.
final _pemCipher = RegExp(
  r'^\s*Proc-Type:\s*4,ENCRYPTED\s*DEK-Info:\s*(AES-[A-Z0-9-]+,[0-9A-Fa-f]{32}|DES-[A-Z0-9-]+,[0-9A-Fa-f]{16})',
);

/// Whether [text] is a private key itself rather than the path of one. PuTTY's format is recognised, not supported.
bool holdsPrivateKey(String text) =>
    text.contains('PRIVATE KEY-----') || text.trimLeft().startsWith('PuTTY-User-Key-File-');

/// The private key in [text] with the line breaks that single-line fields and chat apps drop put back; [text] itself
/// when its lines are intact or it holds no whole key.
String restorePrivateKey(String text) {
  final trimmed = text.trim(), key = _pem.firstMatch(trimmed);
  if (key == null) return trimmed;
  final header = '-----BEGIN ${key[1]}-----', footer = '-----END ${key[1]}-----';
  final lines = trimmed.split('\n');
  if (lines.first.trimRight() == header && lines.last == footer) return trimmed;
  final cipher = _pemCipher.firstMatch(key[2]!);
  final data = key[2]!.substring(cipher?.end ?? 0).replaceAll(RegExp(r'\s'), '');
  return [
    header,
    if (cipher != null) ...['Proc-Type: 4,ENCRYPTED', 'DEK-Info: ${cipher[1]}', ''],
    for (var i = 0; i < data.length; i += 64) data.substring(i, i + 64 < data.length ? i + 64 : data.length),
    footer,
  ].join('\n');
}

/// Metadata of a private key kept in the secure store; the key itself is only behind [privateRef].
class SshKey {
  const SshKey({
    required this.id,
    required this.label,
    required this.algorithm,
    required this.fingerprint,
    required this.publicKey,
    required this.created,
    required this.source,
    this.encrypted = false,
  });

  final String id, label, algorithm, fingerprint;

  /// One `authorized_keys` line.
  final String publicKey;
  final DateTime created;
  final KeySource source;

  /// Stored as given, so it still needs its passphrase.
  final bool encrypted;

  SecretRef get privateRef => SecretRef.privateKey(id);
  SecretRef get passphraseRef => SecretRef.keyPassphrase(id);

  factory SshKey.fromJson(Map<String, dynamic> j) => SshKey(
    id: j['id'] as String,
    label: j['label'] as String? ?? '',
    algorithm: j['algorithm'] as String,
    fingerprint: j['fingerprint'] as String,
    publicKey: j['publicKey'] as String,
    created: DateTime.tryParse(j['created'] as String? ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0),
    source: KeySource.values.asNameMap()[j['source']] ?? KeySource.imported,
    encrypted: j['encrypted'] as bool? ?? false,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'algorithm': algorithm,
    'fingerprint': fingerprint,
    'publicKey': publicKey,
    'created': created.toUtc().toIso8601String(),
    'source': source.name,
    if (encrypted) 'encrypted': true,
  };
}
