import 'dart:convert';
import 'dart:typed_data';

import 'sync_content.dart';

const vaultFormat = 'sshairy-vault';
const vaultVersion = 1;

/// The highest content layout this build understands; a newer vault is never overwritten (docs/WEBDAV_SYNC.md §2).
const vaultContentVersion = 1;

class VaultFormatException implements Exception {
  const VaultFormatException(this.reason);
  final String reason;
}

/// Argon2id settings, stored with each vault so they can change later.
class VaultKdf {
  const VaultKdf({required this.salt, this.memory = 65536, this.iterations = 3, this.parallelism = 1});

  final Uint8List salt;

  /// KiB.
  final int memory;
  final int iterations, parallelism;

  Map<String, Object?> toJson() => {
    'name': 'argon2id',
    'memory': memory,
    'iterations': iterations,
    'parallelism': parallelism,
    'salt': base64.encode(salt),
  };

  static VaultKdf fromJson(Object? raw) {
    if (raw is! Map || raw['name'] != 'argon2id') throw const VaultFormatException('kdf');
    final memory = raw['memory'], iterations = raw['iterations'], parallelism = raw['parallelism'];
    final salt = _bytes(raw['salt']);
    // Bounds keep a hostile file from asking for gigabytes or hours.
    if (memory is! int || memory < 8 || memory > 1024 * 1024) throw const VaultFormatException('kdf');
    if (iterations is! int || iterations < 1 || iterations > 32) throw const VaultFormatException('kdf');
    if (parallelism is! int || parallelism < 1 || parallelism > 16) throw const VaultFormatException('kdf');
    if (salt.length < 16) throw const VaultFormatException('kdf');
    return VaultKdf(salt: salt, memory: memory, iterations: iterations, parallelism: parallelism);
  }

  String get saltText => base64.encode(salt);
}

/// The file on the server: only what is needed to decrypt it is in the clear.
class VaultEnvelope {
  const VaultEnvelope({
    required this.vault,
    required this.revision,
    required this.createdAt,
    required this.kdf,
    required this.nonce,
    required this.data,
  });

  final String vault;
  final int revision;
  final DateTime createdAt;
  final VaultKdf kdf;
  final Uint8List nonce, data;

  /// Fields repeated inside the encrypted payload and compared after decrypting.
  Map<String, Object?> get header => {
    'format': vaultFormat,
    'version': vaultVersion,
    'vault': vault,
    'revision': revision,
    'kdf': kdf.toJson(),
  };

  String encode() => jsonEncode({
    'format': vaultFormat,
    'version': vaultVersion,
    'vault': vault,
    'revision': revision,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'kdf': kdf.toJson(),
    'nonce': base64.encode(nonce),
    'data': base64.encode(data),
  });

  static VaultEnvelope decode(String text) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const VaultFormatException('json');
    }
    if (json is! Map || json['format'] != vaultFormat) throw const VaultFormatException('format');
    final version = json['version'];
    if (version is! int) throw const VaultFormatException('format');
    if (version > vaultVersion) throw const VaultFormatException('newer');
    final vault = json['vault'], revision = json['revision'];
    if (vault is! String || vault.isEmpty || revision is! int || revision < 0) {
      throw const VaultFormatException('format');
    }
    final nonce = _bytes(json['nonce']);
    if (nonce.length != 24) throw const VaultFormatException('format');
    return VaultEnvelope(
      vault: vault,
      revision: revision,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '')?.toUtc() ?? DateTime.utc(1970),
      kdf: VaultKdf.fromJson(json['kdf']),
      nonce: nonce,
      data: _bytes(json['data']),
    );
  }
}

/// What the envelope protects.
class VaultPayload {
  const VaultPayload({required this.content, required this.digestKey, required this.device, required this.savedAt});

  final SyncContent content;

  /// Random per vault and kept across passphrase changes; keys the credential digests in the local base.
  final Uint8List digestKey;
  final String device;
  final DateTime savedAt;

  Uint8List encode(Map<String, Object?> header) => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        ...header,
        'contentVersion': vaultContentVersion,
        'device': device,
        'savedAt': savedAt.toUtc().toIso8601String(),
        'digestKey': base64.encode(digestKey),
        'content': content.toJson(),
      }),
    ),
  );

  /// Rejects a payload whose repeated header differs from the envelope it came in.
  static VaultPayload decode(Uint8List bytes, Map<String, Object?> header) {
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const VaultFormatException('payload');
    }
    if (json is! Map) throw const VaultFormatException('payload');
    for (final MapEntry(:key, :value) in header.entries) {
      if (canonicalJson(json[key]) != canonicalJson(value)) throw const VaultFormatException('tampered');
    }
    final contentVersion = json['contentVersion'];
    if (contentVersion is! int) throw const VaultFormatException('payload');
    if (contentVersion > vaultContentVersion) throw const VaultFormatException('newer');
    final content = json['content'];
    final digestKey = _bytes(json['digestKey']);
    if (content is! Map || digestKey.length != 32) throw const VaultFormatException('payload');
    return VaultPayload(
      content: SyncContent.fromJson(content.cast<String, Object?>()),
      digestKey: digestKey,
      device: json['device'] as String? ?? '',
      savedAt: DateTime.tryParse(json['savedAt'] as String? ?? '')?.toUtc() ?? DateTime.utc(1970),
    );
  }
}

Uint8List _bytes(Object? raw) {
  if (raw is! String) throw const VaultFormatException('format');
  try {
    return base64.decode(raw);
  } on FormatException {
    throw const VaultFormatException('format');
  }
}
