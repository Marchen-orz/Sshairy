import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pinenacl/x25519.dart' show SecretBox, EncryptedMessage;
// pointycastle supplies Argon2id only; nothing else of it is used here.
import 'package:pointycastle/export.dart' show Argon2BytesGenerator, Argon2Parameters;

import '../domain/sync_content.dart';
import '../domain/vault.dart';

/// Decryption failed: a wrong passphrase and a damaged file are deliberately indistinguishable.
class VaultOpenFailure implements Exception {
  const VaultOpenFailure();
}

final _random = Random.secure();

Uint8List randomBytes(int length) => Uint8List.fromList([for (var i = 0; i < length; i++) _random.nextInt(256)]);

String newVaultId() => base64Url.encode(randomBytes(16)).replaceAll('=', '');

VaultKdf newKdf() => VaultKdf(salt: randomBytes(16));

/// Argon2id in a background isolate; with the default settings it takes most of a second.
Future<Uint8List> deriveVaultKey(String passphrase, VaultKdf kdf) {
  final password = Uint8List.fromList(utf8.encode(passphrase));
  final salt = kdf.salt, memory = kdf.memory, iterations = kdf.iterations, lanes = kdf.parallelism;
  return Isolate.run(() {
    final generator = Argon2BytesGenerator()
      ..init(
        Argon2Parameters(
          Argon2Parameters.ARGON2_id,
          salt,
          desiredKeyLength: 32,
          iterations: iterations,
          memory: memory,
          lanes: lanes,
        ),
      );
    final out = Uint8List(32);
    generator.deriveKey(password, 0, out, 0);
    return out;
  });
}

/// Encrypts [payload] under [key] with a fresh nonce.
VaultEnvelope sealVault({
  required String vault,
  required int revision,
  required VaultKdf kdf,
  required Uint8List key,
  required VaultPayload payload,
  DateTime? now,
  String format = vaultFormat,
  int version = vaultVersion,
}) {
  final nonce = randomBytes(24);
  final draft = VaultEnvelope(
    format: format,
    version: version,
    vault: vault,
    revision: revision,
    createdAt: (now ?? DateTime.now()).toUtc(),
    kdf: kdf,
    nonce: nonce,
    data: Uint8List(0),
  );
  final sealed = SecretBox(key).encrypt(payload.encode(draft.header), nonce: nonce);
  return VaultEnvelope(
    format: format,
    version: version,
    vault: vault,
    revision: revision,
    createdAt: draft.createdAt,
    kdf: kdf,
    nonce: nonce,
    data: Uint8List.fromList(sealed.cipherText),
  );
}

VaultPayload openVault(VaultEnvelope envelope, Uint8List key) {
  final Uint8List plain;
  try {
    plain = SecretBox(key).decrypt(EncryptedMessage(nonce: envelope.nonce, cipherText: envelope.data));
  } on Object {
    throw const VaultOpenFailure();
  }
  return VaultPayload.decode(plain, envelope.header);
}

/// HMAC-SHA256 of a credential, so the local base can tell whether one changed without holding it.
String credentialDigest(Uint8List digestKey, Object? value) =>
    base64.encode(Hmac(sha256, digestKey).convert(utf8.encode(canonicalJson(value))).bytes);

/// Lowercase hex SHA-256 of a certificate in DER form.
String certificateFingerprint(Uint8List der) => sha256.convert(der).toString();
