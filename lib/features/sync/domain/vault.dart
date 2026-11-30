import 'dart:convert';
import 'dart:typed_data';

import 'sync_content.dart';

const vaultFormat = 'sshairy-vault';
const vaultVersion = 1;
const backupFormat = 'sshairy-backup';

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
    if (memory is! int || memory < 8 || memory > 65536) throw const VaultFormatException('kdf');
    if (iterations is! int || iterations < 1 || iterations > 3) throw const VaultFormatException('kdf');
    if (parallelism != 1) throw const VaultFormatException('kdf');
    if (salt.length != 16) throw const VaultFormatException('kdf');
    return VaultKdf(salt: salt, memory: memory, iterations: iterations, parallelism: 1);
  }

  String get saltText => base64.encode(salt);
}

/// The file on the server: only what is needed to decrypt it is in the clear.
class VaultEnvelope {
  const VaultEnvelope({
    this.format = vaultFormat,
    required this.vault,
    required this.revision,
    required this.createdAt,
    required this.kdf,
    required this.nonce,
    required this.data,
  });

  final String format, vault;
  final int revision;
  final DateTime createdAt;
  final VaultKdf kdf;
  final Uint8List nonce, data;

  /// Fields repeated inside the encrypted payload and compared after decrypting.
  Map<String, Object?> get header => {
    'format': format,
    'version': vaultVersion,
    if (format == vaultFormat) ...{'vault': vault, 'revision': revision},
    'kdf': kdf.toJson(),
  };

  String encode() => jsonEncode({
    ...header,
    if (format == vaultFormat) 'createdAt': createdAt.toUtc().toIso8601String(),
    'nonce': base64.encode(nonce),
    'data': base64.encode(data),
  });

  static VaultEnvelope decode(String text, {String format = vaultFormat}) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const VaultFormatException('json');
    }
    if (json is! Map || json['format'] != format) throw const VaultFormatException('format');
    final version = json['version'];
    if (version is! int) throw const VaultFormatException('format');
    if (version != vaultVersion) throw const VaultFormatException('version');
    final archive = format == backupFormat;
    final vault = archive ? '' : json['vault'];
    final revision = archive ? 0 : json['revision'];
    if (vault is! String || revision is! int || (!archive && (vault.isEmpty || revision < 1))) {
      throw const VaultFormatException('format');
    }
    final nonce = _bytes(json['nonce']);
    if (nonce.length != 24) throw const VaultFormatException('format');
    return VaultEnvelope(
      format: format,
      vault: vault,
      revision: revision,
      createdAt: archive ? DateTime.utc(1970) : _time(json['createdAt']),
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
        if (header['format'] == vaultFormat) ...{
          'device': device,
          'savedAt': savedAt.toUtc().toIso8601String(),
          'digestKey': base64.encode(digestKey),
        },
        'sections': content.toJson(),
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
    final archive = header['format'] == backupFormat;
    final sections = json['sections'];
    final digestKey = archive ? Uint8List(0) : _bytes(json['digestKey']);
    final device = archive ? '' : json['device'];
    if (sections is! Map<String, Object?> || device is! String || (!archive && digestKey.length != 32)) {
      throw const VaultFormatException('payload');
    }
    final SyncContent content;
    try {
      content = SyncContent.fromJson(sections);
    } on FormatException {
      throw const VaultFormatException('payload');
    }
    return VaultPayload(
      content: content,
      digestKey: digestKey,
      device: device,
      savedAt: archive ? DateTime.utc(1970) : _time(json['savedAt']),
    );
  }
}

DateTime _time(Object? raw) =>
    (raw is String ? DateTime.tryParse(raw)?.toUtc() : null) ?? (throw const VaultFormatException('format'));

Uint8List _bytes(Object? raw) {
  if (raw is! String) throw const VaultFormatException('format');
  try {
    return base64.decode(raw);
  } on FormatException {
    throw const VaultFormatException('format');
  }
}
