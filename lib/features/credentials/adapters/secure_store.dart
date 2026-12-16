import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../foundation/secret.dart';
import 'windows_secret_file.dart';

/// Secrets live only in the OS store; there is no plaintext fallback (docs/SECURITY.md §2).
class SecretStore {
  const SecretStore();

  // The login keychain works for local macOS builds without a provisioning profile or sharing group.
  static const _storage = FlutterSecureStorage(mOptions: MacOsOptions(usesDataProtectionKeychain: false));
  static const _assets = MethodChannel('dev.sshairy.sshairy/assets');
  static final _windows = Platform.isWindows ? WindowsSecretFile.shared() : null;

  Future<Secret?> read(SecretRef ref) async {
    final value = Platform.operatingSystem == 'ohos'
        ? await _assets.invokeMethod<String>('read', {'key': ref.storageKey})
        : await (_windows?.read(ref.storageKey) ?? _storage.read(key: ref.storageKey));
    return value == null ? null : Secret(value);
  }

  Future<void> write(SecretRef ref, Secret value) => Platform.operatingSystem == 'ohos'
      ? _assets.invokeMethod<void>('write', {'key': ref.storageKey, 'value': value.reveal()})
      : _windows?.write(ref.storageKey, value.reveal()) ?? _storage.write(key: ref.storageKey, value: value.reveal());
  Future<void> delete(SecretRef ref) => Platform.operatingSystem == 'ohos'
      ? _assets.invokeMethod<void>('delete', {'key': ref.storageKey})
      : _windows?.delete(ref.storageKey) ?? _storage.delete(key: ref.storageKey);
}
