import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, Platform;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/json_file.dart';
import '../../../foundation/secret.dart';
import '../../credentials/api.dart';
import '../adapters/vault_crypto.dart';
import '../adapters/webdav_client.dart';
import '../domain/remote.dart';
import '../domain/sync_content.dart';
import '../domain/vault.dart';
import '../domain/webdav_config.dart';
import 'sync_local.dart';

/// Why a sync stopped. None of them carries server text, addresses or paths (docs/WEBDAV_SYNC.md §6).
enum SyncFailure {
  /// No usable key for the vault on the server: first unlock, or its passphrase changed elsewhere.
  passphrase,

  /// A wrong passphrase and a damaged file are deliberately the same answer.
  wrongPassphrase,

  /// The server now holds a different vault (rebuilt elsewhere).
  vaultChanged,
  unsupportedFormat,
  damaged,
  localInvalid,
  localWrite,

  /// Automatic sync met conflicts and waits for the user.
  conflicts,

  /// The server kept changing while this device tried to write.
  busy,
  auth,
  certificate,
  network,
  timeout,
  tooLarge,
  readOnly,
  backupExists,
  restoreLocalWrite,
  server,
}

class SyncError implements Exception {
  const SyncError(this.failure, {this.certificate, this.section});
  final SyncSection? section;
  final SyncFailure failure;

  /// SHA-256 of a certificate the system does not trust, for [SyncFailure.certificate].
  final String? certificate;

  @override
  String toString() => 'SyncError(${failure.name})';
}

class SyncStatus {
  const SyncStatus({
    this.config = const WebDavConfig(),
    this.running = false,
    this.lastSync,
    this.revision,
    this.error,
    this.conflicts = const [],
    this.retained = false,
  });

  final WebDavConfig config;
  final bool running;
  final DateTime? lastSync;
  final int? revision;
  final SyncError? error;

  /// Left by an automatic sync for the user to decide.
  final List<SyncConflict> conflicts;
  final bool retained;

  bool get connected => config.configured && config.vault != null;

  SyncStatus copyWith({
    WebDavConfig? config,
    bool? running,
    DateTime? lastSync,
    int? revision,
    SyncError? Function()? error,
    List<SyncConflict>? conflicts,
    bool? retained,
  }) => SyncStatus(
    config: config ?? this.config,
    running: running ?? this.running,
    lastSync: lastSync ?? this.lastSync,
    revision: revision ?? this.revision,
    error: error == null ? this.error : error(),
    conflicts: conflicts ?? this.conflicts,
    retained: retained ?? this.retained,
  );
}

/// The server settings being tried before they are saved.
class WebDavDraft {
  const WebDavDraft(this.config, this.password);
  final WebDavConfig config;
  final String password;
}

/// One version on the server: the current one has [name] `vault.json`.
class VaultVersion {
  const VaultVersion(this.name, this.revision, this.time);
  final String name;
  final int revision;
  final DateTime time;
  bool get current => name == currentVault;
}

class VaultSummary {
  const VaultSummary(this.device, this.savedAt, this.counts);
  final String device;
  final DateTime savedAt;
  final Map<SyncSection, int> counts;
}

const currentVault = 'vault.json';
const historyLimit = 20;
const minPassphraseLength = 8;
final _historyName = RegExp(r'^vault-(\d+)-(\d{8}T\d{6}Z)\.json$');

typedef VaultRemoteFactory = VaultRemote Function(WebDavConfig config, String password);

final vaultRemoteFactoryProvider = Provider<VaultRemoteFactory>(
  (_) =>
      (config, password) => WebDavClient(
        base: Uri.parse(config.url.trim()),
        folder: folderSegments(config.folder) ?? const ['sshairy'],
        username: config.username,
        password: password,
        pinnedCertificate: config.pinnedCertificate,
      ),
);

/// Fresh Argon2id settings for a new key; tests use cheaper ones.
final vaultKdfProvider = Provider<VaultKdf Function()>((_) => newKdf);

final syncProvider = NotifierProvider<SyncController, SyncStatus>(SyncController.new);

/// Runs WebDAV sync (docs/WEBDAV_SYNC.md §3–§5). Not reachable from capabilities, MCP or AI (SECURITY §6).
class SyncController extends Notifier<SyncStatus> {
  late final String _dir = ref.read(dataDirProvider);
  late final _configFile = JsonFile('$_dir/webdav.json', validate: _validateConfig);
  late final _baseFile = JsonFile('$_dir/sync/base.json', validate: _validateBase);
  SyncCredentials get _secrets => ref.read(syncCredentialsProvider);
  SyncLocal get _local => ref.read(syncLocalProvider);

  Future<void> _queue = Future.value();
  Timer? _timer;
  var _failures = 0;
  var _applying = false;
  (String, String, String, String?)? _conditional;

  static void _validateConfig(Map<String, dynamic> json) {
    WebDavConfig.fromJson(json);
  }

  static void _validateBase(Map<String, dynamic> json) {
    if (json['vault'] is! String || json['vaultRevision'] is! int || json['sections'] is! Map) {
      throw const FormatException('invalid sync base');
    }
  }

  @override
  SyncStatus build() {
    WebDavConfig config;
    try {
      final json = _configFile.read();
      config = json == null ? const WebDavConfig() : WebDavConfig.fromJson(json);
    } on Object {
      config = const WebDavConfig();
    }
    final base = _readBase();
    ref.onDispose(() => _timer?.cancel());
    final changes = _local.changes.listen((_) => _localChanged());
    ref.onDispose(changes.cancel);
    final status = SyncStatus(
      config: config,
      lastSync: base?.vault == config.vault ? base?.syncedAt : null,
      revision: base?.vault == config.vault ? base?.revision : null,
    );
    if (config.autoSync && status.connected) _schedule(const Duration(seconds: 5));
    return status;
  }

  // ---- connecting ----

  Future<WebDavDraft> connectionDraft({
    required String url,
    required String username,
    required String folder,
    required String password,
  }) async {
    final saved = state.config;
    final old = Uri.tryParse(saved.url), next = Uri.tryParse(url);
    final sameOrigin =
        saved.configured &&
        old != null &&
        next != null &&
        old.hasAuthority &&
        next.hasAuthority &&
        old.scheme == next.scheme &&
        old.host == next.host &&
        old.port == next.port;
    final config = saved.copyWith(
      url: url,
      username: username,
      folder: folder,
      pinnedCertificate: () => sameOrigin ? saved.pinnedCertificate : null,
      purgeCredentials: false,
    );
    final reusePassword = password.isEmpty && sameOrigin && username == saved.username;
    return WebDavDraft(config, reusePassword ? await _password() : password);
  }

  /// Returns whether a vault exists. A standalone test also checks writes, without touching the vault or settings.
  Future<bool> probe(WebDavDraft draft, {bool checkWrites = false}) => _guard(() async {
    final remote = _open(draft.config, draft.password);
    try {
      await remote.ensureFolder();
      final file = await remote.get(currentVault);
      if (checkWrites) {
        if (file != null && !_strong(file.etag)) throw const SyncError(SyncFailure.readOnly);
        await _verifyConditional(remote);
      }
      return file != null;
    } finally {
      remote.close();
    }
  });

  /// A connection edit to an already unlocked vault doesn't require the encryption passphrase again.
  Future<bool> updateConnection(WebDavDraft draft) => _serial(
    () => _guard(() async {
      final saved = state.config;
      if (saved.vault == null) return false;
      final remote = _open(draft.config, draft.password);
      try {
        final file = await remote.get(currentVault);
        if (file == null) return false;
        final envelope = _decode(file.text);
        if (envelope.vault != saved.vault) return false;
        _checkConnectionRevision(envelope);
        final _VaultKey key;
        try {
          key = await _storedKey(saved);
        } on SyncError catch (e) {
          if (e.failure == SyncFailure.passphrase) return false;
          rethrow;
        }
        if (envelope.kdf.saltText != key.kdf.saltText) return false;
        _openPayload(envelope, key.key);
        final config = draft.config;
        await _saveBinding(
          saved.copyWith(
            url: config.url,
            folder: config.folder,
            username: config.username,
            allowUnsafeWrites: config.allowUnsafeWrites,
            pinnedCertificate: () => config.pinnedCertificate,
          ),
          draft.password,
        );
        state = state.copyWith(error: () => null, conflicts: const []);
        if (state.config.autoSync) _schedule(const Duration(seconds: 5));
        return true;
      } finally {
        remote.close();
      }
    }),
  );

  void _checkConnectionRevision(VaultEnvelope envelope) {
    final base = _readBase();
    if (base != null && base.vault == envelope.vault && envelope.revision < base.revision) {
      throw const SyncError(SyncFailure.busy);
    }
  }

  /// Starts a vault on the server from this device's data.
  Future<void> create(WebDavDraft draft, String passphrase) => _serial(() async {
    _checkPassphrase(passphrase);
    await _guard(() async {
      final remote = _open(draft.config, draft.password);
      try {
        await remote.ensureFolder();
        final key = _VaultKey(newVaultId(), ref.read(vaultKdfProvider)(), Uint8List(0), randomBytes(32));
        final unlocked = key.withKey(await deriveVaultKey(passphrase, key.kdf));
        final config = draft.config.copyWith(vault: () => unlocked.vault);
        if (await remote.get(currentVault) != null) throw const SyncError(SyncFailure.busy);
        final content = await _initialContent(config);
        if (!config.allowUnsafeWrites) await _checkConditional(remote, config);
        await remote.put(currentVault, _seal(unlocked, 1, content), ifNoneMatch: true);
        await _saveConnection(draft, config, unlocked);
        await _saveBase(unlocked, 1, content, config);
        if (config.autoSync) _schedule(const Duration(seconds: 5));
      } finally {
        remote.close();
      }
    });
  });

  /// Opens the vault on the server with [passphrase], then syncs. Returns conflicts the first sync left.
  Future<List<SyncConflict>> unlock(WebDavDraft draft, String passphrase) => _serial(() async {
    await _guard(() async {
      final remote = _open(draft.config, draft.password);
      try {
        final file = await remote.get(currentVault) ?? (throw const SyncError(SyncFailure.vaultChanged));
        final envelope = _decode(file.text);
        final key = await deriveVaultKey(passphrase, envelope.kdf);
        final payload = _openPayload(envelope, key);
        final unlocked = _VaultKey(envelope.vault, envelope.kdf, key, payload.digestKey);
        final config = draft.config.copyWith(vault: () => envelope.vault);
        _checkConnectionRevision(envelope);
        if (_readBase()?.vault != envelope.vault) await _clearBase();
        await _saveConnection(draft, config, unlocked);
      } finally {
        remote.close();
      }
    });
    return _syncNow(const {}, manual: true);
  });

  /// [unlock] with the saved server settings, after the passphrase changed or the vault was rebuilt elsewhere.
  Future<List<SyncConflict>> unlockSaved(String passphrase) async =>
      unlock(WebDavDraft(state.config, await _password()), passphrase);

  Future<void> trustCertificate(String fingerprint) =>
      _serial(() => _saveConfig(state.config.copyWith(pinnedCertificate: () => fingerprint)));

  Future<void> disconnect() => _serial(() async {
    _timer?.cancel();
    _conditional = null;
    final vault = state.config.vault;
    if (vault != null) await _secrets.clearVaultKey(vault);
    await _secrets.clearWebDavPassword();
    await _clearBase();
    await _saveConfig(const WebDavConfig());
    state = SyncStatus(config: state.config);
  });

  Future<void> setAutoSync(bool value) => _serial(() async {
    await _saveConfig(state.config.copyWith(autoSync: value));
    _timer?.cancel();
    if (value && state.connected) _schedule(const Duration(seconds: 5));
  });

  Future<void> setUnsafeWrites(bool value) => _serial(() async {
    await _saveConfig(state.config.copyWith(allowUnsafeWrites: value));
    _conditional = null;
    state = state.copyWith(error: () => null);
  });

  Future<void> setCategories(Set<SyncCategory> categories, {required bool credentials}) => _serial(() async {
    await _changeSelection(state.config.copyWith(categories: Set.unmodifiable(categories), credentials: credentials));
  });

  Future<void> setCredentials(bool value, {bool purge = false}) async {
    await _serial(() => _changeSelection(state.config.copyWith(credentials: value, purgeCredentials: !value && purge)));
    if (state.connected && (value || purge)) unawaited(sync().then((_) {}, onError: (Object _) {}));
  }

  Future<void> _changeSelection(WebDavConfig config) async {
    final base = _readBase();
    if (base != null && base.vault == config.vault) {
      final retained = base.content.select(config.selection.intersection(state.config.selection));
      await _writeBase(base.vault, base.revision, base.syncedAt, retained);
    }
    await _saveConfig(config);
    state = state.copyWith(error: () => null, conflicts: const [], retained: false);
    if (config.autoSync && state.connected) _schedule(const Duration(seconds: 5));
  }

  // ---- syncing ----

  /// Syncs now. Returns the conflicts still undecided; [choices] decides them by [SyncConflict.key].
  Future<List<SyncConflict>> sync({Map<String, SyncSide> choices = const {}}) =>
      _serial(() => _syncNow(choices, manual: true));

  Future<List<SyncConflict>> _syncNow(Map<String, SyncSide> choices, {required bool manual}) async {
    _timer?.cancel();
    state = state.copyWith(running: true, error: () => null, retained: false);
    try {
      final conflicts = await _guard(() => _run(choices));
      if (conflicts.isNotEmpty && !manual) {
        state = state.copyWith(conflicts: conflicts);
        throw const SyncError(SyncFailure.conflicts);
      }
      _failures = 0;
      state = state.copyWith(running: false, conflicts: conflicts);
      if (state.config.autoSync && conflicts.isEmpty) _schedule(const Duration(minutes: 15));
      return conflicts;
    } on Object catch (cause) {
      final error = cause is SyncError ? cause : const SyncError(SyncFailure.localWrite);
      state = state.copyWith(running: false, error: () => error);
      if (state.config.autoSync && _retryable(error.failure)) {
        _schedule(const [Duration(minutes: 1), Duration(minutes: 5), Duration(minutes: 15)][_failures.clamp(0, 2)]);
        _failures++;
      }
      throw error;
    }
  }

  static bool _retryable(SyncFailure f) => switch (f) {
    SyncFailure.network || SyncFailure.timeout || SyncFailure.server || SyncFailure.busy => true,
    _ => false,
  };

  Future<List<SyncConflict>> _run(Map<String, SyncSide> choices) async {
    final config = state.config;
    final unlocked = await _storedKey(config);
    final remote = _open(config, await _password());
    try {
      await remote.ensureFolder();
      var base = _readBase();
      if (base != null && base.vault != config.vault) base = null;
      for (var attempt = 0; attempt < 3; attempt++) {
        final file = await remote.get(currentVault);
        if (file == null) throw const SyncError(SyncFailure.vaultChanged);
        final envelope = _decode(file.text);
        if (envelope.vault != config.vault) throw const SyncError(SyncFailure.vaultChanged);
        if (envelope.kdf.saltText != unlocked.kdf.saltText) throw const SyncError(SyncFailure.passphrase);
        final payload = _openPayload(envelope, unlocked.key);
        final key = unlocked.withDigest(payload.digestKey);
        final local = await _export(config);
        final merge = _merge(base, local, payload.content, key, config, choices);
        final open = [
          for (final c in merge.conflicts)
            if (!choices.containsKey(c.key)) c,
        ];
        if (open.isNotEmpty) return merge.conflicts;
        final selected = merge.content.select(config.selection);
        final retained = await _protectOwners(local, payload.content, selected, config);
        final nextLocal = local.withSections(selected);
        final nextCloud = payload.content.withSections(selected);
        if (config.purgeCredentials) {
          nextCloud[SyncSection.credentials].clear();
        } else if (config.credentials) {
          pruneCredentials(nextLocal, removedFrom: local);
          pruneCredentials(nextCloud, removedFrom: payload.content);
        }
        _validate(nextLocal);
        _validateReferences(local, nextLocal);
        _validateReferences(payload.content, nextCloud);
        final write = !payload.content.sameAs(nextCloud);
        if (write) await _prepareWrite(remote, file, config);
        if (!(await _export(config)).sameAs(local)) throw const SyncError(SyncFailure.busy);
        await _apply(local, nextLocal, config);
        if (!write) {
          await _saveBase(key, envelope.revision, nextCloud, config);
          await _finishPurge(config);
          state = state.copyWith(retained: retained);
          return const [];
        }
        final revision = envelope.revision + 1;
        if (!await _replace(remote, file, envelope.revision, _seal(key, revision, nextCloud))) {
          base = _Base(
            config.vault!,
            envelope.revision,
            DateTime.now(),
            _project(payload.content.select(config.selection), key),
          );
          continue;
        }
        await _saveBase(key, revision, nextCloud, config);
        state = state.copyWith(retained: retained);
        await _finishPurge(config);
        await _pruneHistory(remote);
        return const [];
      }
      throw const SyncError(SyncFailure.busy);
    } finally {
      remote.close();
    }
  }

  SyncMerge _merge(
    _Base? base,
    SyncContent local,
    SyncContent remote,
    _VaultKey key,
    WebDavConfig config,
    Map<String, SyncSide> choices,
  ) {
    final sections = config.selection;
    final b = base?.content.select(sections.intersection(remote.present));
    if (b != null && remote[SyncSection.credentials].isEmpty) b[SyncSection.credentials].clear();
    return mergeSync(
      base: b,
      local: local.select(sections),
      remote: remote.select(sections),
      project: (section, value) => section == SyncSection.credentials ? credentialDigest(key.digest, value) : value,
      choices: choices,
    );
  }

  void _validate(SyncContent next) {
    try {
      _local.validate(next);
    } on SyncLocalInvalid catch (e) {
      throw SyncError(SyncFailure.localInvalid, section: e.section);
    }
  }

  void _validateReferences(SyncContent current, SyncContent next) {
    if (_local case final SyncLocalProtection protection) {
      try {
        protection.validateRemote(current, next);
      } on SyncLocalInvalid catch (e) {
        throw SyncError(SyncFailure.localInvalid, section: e.section);
      }
    }
  }

  Future<bool> _protectOwners(SyncContent local, SyncContent cloud, SyncContent next, WebDavConfig config) async {
    final needs = <SyncSection, Set<String>>{SyncSection.hosts: {}, SyncSection.keys: {}};
    if (!config.credentials && !config.purgeCredentials) {
      for (final id in cloud[SyncSection.credentials].keys) {
        final parts = id.split('/');
        if (parts.length != 3) continue;
        if (parts[0] == 'host') needs[SyncSection.hosts]!.add(parts[1]);
        if (parts[0] == 'key') needs[SyncSection.keys]!.add(parts[1]);
      }
    }
    if (!config.categories.contains(SyncCategory.bookmarks)) {
      needs[SyncSection.hosts]!.addAll({...local[SyncSection.bookmarks].keys, ...cloud[SyncSection.bookmarks].keys});
    }
    if (!config.categories.contains(SyncCategory.forwards)) {
      for (final value in [...local[SyncSection.forwards].values, ...cloud[SyncSection.forwards].values]) {
        if (value is Map && value['hostId'] is String) needs[SyncSection.hosts]!.add(value['hostId'] as String);
      }
    }
    if (_local case final SyncLocalProtection protection) {
      if (next.present.contains(SyncSection.keys) && !next.present.contains(SyncSection.hosts)) {
        try {
          needs[SyncSection.keys]!.addAll(protection.referencedKeys(local));
          needs[SyncSection.keys]!.addAll(protection.referencedKeys(cloud));
        } on Object {
          throw const SyncError(SyncFailure.localInvalid, section: SyncSection.hosts);
        }
      }
      final protected = await protection.protectedOwners(local, next, credentials: config.credentials);
      for (final section in needs.keys) {
        needs[section]!.addAll(protected[section] ?? const {});
      }
    }
    var retained = false;
    for (final section in needs.keys.where(next.present.contains)) {
      for (final id in needs[section]!) {
        final entry = local[section][id] ?? cloud[section][id];
        if (entry != null && !next[section].containsKey(id)) {
          next[section][id] = entry;
          retained = true;
        }
      }
    }
    return retained;
  }

  Future<void> _apply(SyncContent local, SyncContent next, WebDavConfig config, {bool deleteCredentials = true}) async {
    _applying = true;
    try {
      await _local.apply(local, next, credentials: config.credentials, deleteCredentials: deleteCredentials);
    } on SyncLocalInvalid {
      throw const SyncError(SyncFailure.localInvalid);
    } on SyncError {
      rethrow;
    } on Object {
      throw const SyncError(SyncFailure.localWrite);
    } finally {
      _applying = false;
    }
  }

  static bool _strong(String? tag) => tag != null && tag.length >= 2 && tag.startsWith('"') && tag.endsWith('"');

  Future<void> _prepareWrite(VaultRemote remote, WebDavFile file, WebDavConfig config) async {
    // The user accepted that this server ignores preconditions; the probe would only refuse writes.
    if (config.allowUnsafeWrites) return;
    if (!_strong(file.etag)) throw const SyncError(SyncFailure.readOnly);
    await _checkConditional(remote, config);
  }

  Future<void> _checkConditional(VaultRemote remote, WebDavConfig config) async {
    final scope = (config.url, config.username, config.folder, config.pinnedCertificate);
    if (_conditional == scope) return;
    await _verifyConditional(remote);
    _conditional = scope;
  }

  /// Verify preconditions on a disposable file, never on the user's vault.
  Future<void> _verifyConditional(VaultRemote remote) async {
    final name = 'probe-${newVaultId()}.tmp';
    await remote.put(name, '{}', ifNoneMatch: true);
    try {
      final etag = (await remote.get(name))?.etag;
      if (!_strong(etag)) throw const SyncError(SyncFailure.readOnly);
      for (final create in [true, false]) {
        try {
          await remote.put(name, '{}', ifNoneMatch: create, ifMatch: create ? null : '"${newVaultId()}"');
        } on WebDavException catch (e) {
          if (e.error == WebDavError.conflict) continue;
          rethrow;
        }
        throw const SyncError(SyncFailure.readOnly);
      }
      try {
        await remote.put(name, '{"matched":true}', ifMatch: etag);
      } on WebDavException catch (e) {
        if (e.error == WebDavError.conflict) throw const SyncError(SyncFailure.readOnly);
        rethrow;
      }
    } finally {
      await remote.delete(name);
    }
  }

  Future<bool> _replace(VaultRemote remote, WebDavFile file, int oldRevision, String text) async {
    await remote.put(_historyFile(oldRevision, DateTime.now()), file.text);
    try {
      await remote.put(currentVault, text, ifMatch: file.etag);
      return true;
    } on WebDavException catch (e) {
      if (e.error == WebDavError.conflict) return false;
      rethrow;
    }
  }

  Future<void> _pruneHistory(VaultRemote remote) async {
    try {
      final versions = _parseHistory(await remote.list('history/'));
      for (final old in versions.skip(historyLimit)) {
        await remote.delete('history/${old.name}');
      }
    } on WebDavException {
      // Pruning can wait for the next sync.
    }
  }

  Future<void> _finishPurge(WebDavConfig config) async {
    if (config.purgeCredentials) await _saveConfig(state.config.copyWith(purgeCredentials: false));
  }

  // ---- passphrase and history ----

  Future<void> changePassphrase(String passphrase) => _serial(() async {
    _checkPassphrase(passphrase);
    await _guard(() async {
      final config = state.config;
      final unlocked = await _storedKey(config);
      final remote = _open(config, await _password());
      try {
        await remote.ensureFolder();
        final file = await remote.get(currentVault) ?? (throw const SyncError(SyncFailure.vaultChanged));
        final envelope = _decode(file.text);
        if (envelope.vault != config.vault) throw const SyncError(SyncFailure.vaultChanged);
        if (envelope.kdf.saltText != unlocked.kdf.saltText) throw const SyncError(SyncFailure.passphrase);
        final payload = _openPayload(envelope, unlocked.key);
        await _prepareWrite(remote, file, config);
        final kdf = ref.read(vaultKdfProvider)();
        final next = _VaultKey(envelope.vault, kdf, await deriveVaultKey(passphrase, kdf), payload.digestKey);
        final revision = envelope.revision + 1;
        if (!await _replace(remote, file, envelope.revision, _seal(next, revision, payload.content))) {
          throw const SyncError(SyncFailure.busy);
        }
        await _storeKey(next);
        await _pruneHistory(remote);
      } finally {
        remote.close();
      }
    });
  });

  /// Rebuilds in a separate folder so the old vault and its unselected data remain recoverable.
  Future<void> rebuild(String passphrase) => _serial(() async {
    _checkPassphrase(passphrase);
    await _guard(() async {
      final old = state.config;
      final config = old.copyWith(folder: '${old.folder}-recovery-${newVaultId()}', purgeCredentials: false);
      final password = await _password();
      final remote = _open(config, password);
      try {
        await remote.ensureFolder();
        if (await remote.get(currentVault) != null) throw const SyncError(SyncFailure.busy);
        final kdf = ref.read(vaultKdfProvider)();
        final key = _VaultKey(newVaultId(), kdf, await deriveVaultKey(passphrase, kdf), randomBytes(32));
        final updated = config.copyWith(vault: () => key.vault);
        final content = await _initialContent(updated);
        if (!updated.allowUnsafeWrites) await _checkConditional(remote, updated);
        await remote.put(currentVault, _seal(key, 1, content), ifNoneMatch: true);
        await _saveConnection(WebDavDraft(updated, password), updated, key);
        await _saveBase(key, 1, content, updated);
      } finally {
        remote.close();
      }
    });
  });

  Future<List<VaultVersion>> versions() => _guard(() async {
    final config = state.config;
    final remote = _open(config, await _password());
    try {
      final current = await remote.get(currentVault);
      final envelope = current == null ? null : _decode(current.text);
      return [
        if (envelope != null) VaultVersion(currentVault, envelope.revision, envelope.createdAt),
        ..._parseHistory(await remote.list('history/')),
      ];
    } finally {
      remote.close();
    }
  });

  Future<VaultSummary> inspect(VaultVersion version, {String? passphrase}) => _guard(() async {
    final payload = await _openVersion(version, passphrase);
    return VaultSummary(payload.device, payload.savedAt, {
      for (final s in payload.content.present.intersection(state.config.selection)) s: payload.content.count(s),
    });
  });

  Future<void> restore(VaultVersion version, {String? passphrase, Set<SyncCategory>? categories}) => _serial(() async {
    await _guard(() async {
      final config = state.config;
      final sections = categories == null
          ? config.selection
          : config.selection.intersection(SyncCategory.sectionsOf(categories));
      final restored = (await _openVersion(version, passphrase)).content.select(sections);
      if (restored.present.isEmpty) return;
      final unlocked = await _storedKey(config);
      final remote = _open(config, await _password());
      try {
        final file = await remote.get(currentVault) ?? (throw const SyncError(SyncFailure.vaultChanged));
        final envelope = _decode(file.text);
        if (envelope.vault != config.vault) throw const SyncError(SyncFailure.vaultChanged);
        if (envelope.kdf.saltText != unlocked.kdf.saltText) throw const SyncError(SyncFailure.passphrase);
        final payload = _openPayload(envelope, unlocked.key);
        final key = unlocked.withDigest(payload.digestKey);
        final local = await _export(config);
        final cloud = payload.content;
        final scope = config.copyWith(
          categories: {
            for (final c in SyncCategory.ordinary)
              if (restored.includes(c)) c,
          },
          credentials: restored.includes(SyncCategory.credentials),
        );
        if (await _protectOwners(local, cloud, restored, scope)) throw const SyncError(SyncFailure.localInvalid);
        final nextLocal = local.withSections(restored);
        final nextCloud = cloud.withSections(restored);
        if (restored.present.contains(SyncSection.knownHosts)) {
          for (final (current, next) in [(local, nextLocal), (cloud, nextCloud)]) {
            for (final entry in current[SyncSection.knownHosts].entries) {
              if (next[SyncSection.knownHosts].containsKey(entry.key)) {
                next[SyncSection.knownHosts][entry.key] = entry.value;
              }
            }
          }
        }
        if (restored.present.contains(SyncSection.credentials)) {
          nextLocal[SyncSection.credentials].addAll(local[SyncSection.credentials]);
          nextLocal[SyncSection.credentials].addAll(restored[SyncSection.credentials]);
          pruneCredentials(nextCloud, removedFrom: cloud);
        }
        _validate(nextLocal);
        _validateReferences(local, nextLocal);
        _validateReferences(cloud, nextCloud);
        await _prepareWrite(remote, file, config);
        if (!(await _export(config)).sameAs(local)) throw const SyncError(SyncFailure.busy);
        final revision = envelope.revision + 1;
        if (!await _replace(remote, file, envelope.revision, _seal(key, revision, nextCloud))) {
          throw const SyncError(SyncFailure.busy);
        }
        try {
          await _apply(local, nextLocal, scope, deleteCredentials: false);
        } on SyncError {
          throw const SyncError(SyncFailure.restoreLocalWrite);
        }
        final base = _readBase();
        final projected = _project(nextCloud.select(restored.present), key);
        await _writeBase(
          key.vault,
          revision,
          DateTime.now(),
          (base?.content ?? SyncContent({}, const {})).withSections(projected),
        );
        await _pruneHistory(remote);
      } finally {
        remote.close();
      }
    });
  });

  Future<VaultPayload> _openVersion(VaultVersion version, String? passphrase) async {
    final config = state.config;
    final remote = _open(config, await _password());
    try {
      final file = version.current ? await remote.get(currentVault) : await remote.get('history/${version.name}');
      if (file == null) throw const SyncError(SyncFailure.damaged);
      final envelope = _decode(file.text);
      if (envelope.revision != version.revision) throw const SyncError(SyncFailure.busy);
      Uint8List key;
      if (passphrase != null) {
        key = await deriveVaultKey(passphrase, envelope.kdf);
      } else {
        final stored = await _storedKey(config);
        if (envelope.vault != stored.vault || envelope.kdf.saltText != stored.kdf.saltText) {
          throw const SyncError(SyncFailure.passphrase);
        }
        key = stored.key;
      }
      return _openPayload(envelope, key);
    } finally {
      remote.close();
    }
  }

  // ---- helpers ----

  Future<T> withLocalWrite<T>(Future<T> Function() action) => _serial(action);

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _queue.then((_) => action());
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Turns transport and format failures into [SyncError]s that are safe to show and log.
  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on SyncError {
      rethrow;
    } on WebDavException catch (e) {
      throw SyncError(switch (e.error) {
        WebDavError.auth => SyncFailure.auth,
        WebDavError.certificate => SyncFailure.certificate,
        WebDavError.conflict => SyncFailure.busy,
        WebDavError.network => SyncFailure.network,
        WebDavError.timeout => SyncFailure.timeout,
        WebDavError.tooLarge => SyncFailure.tooLarge,
        WebDavError.server || WebDavError.redirect => SyncFailure.server,
      }, certificate: e.certificate);
    } on VaultFormatException catch (e) {
      throw SyncError(e.reason == 'version' ? SyncFailure.unsupportedFormat : SyncFailure.damaged);
    } on VaultOpenFailure {
      throw const SyncError(SyncFailure.wrongPassphrase);
    }
  }

  void _checkPassphrase(String passphrase) {
    if (passphrase.length < minPassphraseLength) throw ArgumentError('passphrase too short');
  }

  VaultRemote _open(WebDavConfig config, String password) {
    if (checkWebDavUrl(config.url) != null || folderSegments(config.folder) == null) {
      throw ArgumentError('invalid WebDAV settings');
    }
    return ref.read(vaultRemoteFactoryProvider)(config, password);
  }

  Future<String> _password() async => (await _secrets.readWebDavPassword())?.reveal() ?? '';

  VaultEnvelope _decode(String text) => VaultEnvelope.decode(text);

  VaultPayload _openPayload(VaultEnvelope envelope, Uint8List key) => openVault(envelope, key);

  String _seal(_VaultKey key, int revision, SyncContent content) => sealVault(
    vault: key.vault,
    revision: revision,
    kdf: key.kdf,
    key: key.key,
    payload: VaultPayload(content: content, digestKey: key.digest, device: _device, savedAt: DateTime.now()),
  ).encode();

  static String get _device {
    try {
      return Platform.localHostname;
    } on Object {
      return '';
    }
  }

  Future<SyncContent> _export(WebDavConfig config) async {
    try {
      return await _local.export(credentials: config.credentials);
    } on Object {
      throw const SyncError(SyncFailure.localInvalid);
    }
  }

  Future<SyncContent> _initialContent(WebDavConfig config) async {
    final selected = (await _export(config)).select(config.selection);
    _validateReferences(SyncContent({}, const {}), selected);
    return selected;
  }

  static String _historyFile(int revision, DateTime time) {
    final t = time.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'history/vault-$revision-${t.year.toString().padLeft(4, '0')}${two(t.month)}${two(t.day)}'
        'T${two(t.hour)}${two(t.minute)}${two(t.second)}Z.json';
  }

  /// Newest first.
  static List<VaultVersion> _parseHistory(List<String> names) {
    final versions = <VaultVersion>[];
    for (final name in names) {
      final match = _historyName.firstMatch(name);
      if (match == null) continue;
      final s = match[2]!;
      final time = DateTime.tryParse(
        '${s.substring(0, 4)}-${s.substring(4, 6)}-${s.substring(6, 8)}T'
        '${s.substring(9, 11)}:${s.substring(11, 13)}:${s.substring(13, 15)}Z',
      );
      versions.add(VaultVersion(name, int.parse(match[1]!), time ?? DateTime.utc(1970)));
    }
    return versions..sort((a, b) {
      final byRevision = b.revision.compareTo(a.revision);
      return byRevision != 0 ? byRevision : b.time.compareTo(a.time);
    });
  }

  Future<_VaultKey> _storedKey(WebDavConfig config) async {
    final vault = config.vault;
    if (!config.configured || vault == null) throw const SyncError(SyncFailure.passphrase);
    final raw = (await _secrets.readVaultKey(vault))?.reveal();
    if (raw == null) throw const SyncError(SyncFailure.passphrase);
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final kdf = VaultKdf.fromJson(json['kdf']);
      final key = base64.decode(json['key'] as String), digest = base64.decode(json['digest'] as String);
      if (key.length != 32 || digest.length != 32) throw const FormatException('vault key');
      return _VaultKey(vault, kdf, key, digest);
    } on Object {
      throw const SyncError(SyncFailure.passphrase);
    }
  }

  Future<void> _storeKey(_VaultKey key) => _secrets.saveVaultKey(
    key.vault,
    Secret(jsonEncode({'kdf': key.kdf.toJson(), 'key': base64.encode(key.key), 'digest': base64.encode(key.digest)})),
  );

  Future<void> _saveConnection(WebDavDraft draft, WebDavConfig config, _VaultKey key) async {
    final old = state.config.vault;
    await _storeKey(key);
    await _saveBinding(config, draft.password);
    if (old != key.vault) {
      state = SyncStatus(config: config);
      if (old != null) await _secrets.clearVaultKey(old);
    } else {
      state = state.copyWith(error: () => null, conflicts: const []);
    }
  }

  Future<void> _saveBinding(WebDavConfig config, String password) async {
    final previous = await _secrets.readWebDavPassword();
    final changed = previous?.reveal() != password;
    if (changed) await _secrets.saveWebDavPassword(Secret(password));
    try {
      await _saveConfig(config);
    } on Object {
      if (changed) {
        if (previous == null) {
          await _secrets.clearWebDavPassword();
        } else {
          await _secrets.saveWebDavPassword(previous);
        }
      }
      rethrow;
    }
    _conditional = null;
  }

  Future<void> _saveConfig(WebDavConfig config) async {
    await _configFile.write({'schemaVersion': 1, ...config.toJson()});
    state = state.copyWith(config: config);
  }

  _Base? _readBase() {
    try {
      final json = _baseFile.read();
      if (json == null || json['vault'] == '') return null;
      return _Base(
        json['vault'] as String,
        json['vaultRevision'] as int,
        DateTime.parse(json['syncedAt'] as String).toUtc(),
        SyncContent.fromJson((json['sections'] as Map).cast<String, Object?>()),
      );
    } on Object {
      return null;
    }
  }

  /// The base keeps credentials only as digests (docs/WEBDAV_SYNC.md §3).
  SyncContent _project(SyncContent content, _VaultKey vaultKey) {
    final projected = content.copy();
    projected.sections[SyncSection.credentials] = {
      for (final MapEntry(key: id, :value) in content[SyncSection.credentials].entries)
        id: credentialDigest(vaultKey.digest, value),
    };
    return projected;
  }

  Future<void> _saveBase(_VaultKey key, int revision, SyncContent content, WebDavConfig config) =>
      _writeBase(key.vault, revision, DateTime.now(), _project(content.select(config.selection), key));

  Future<void> _writeBase(String vault, int revision, DateTime now, SyncContent projected) async {
    await Directory('$_dir/sync').create(recursive: true);
    await _baseFile.write({
      'schemaVersion': 1,
      'vault': vault,
      'vaultRevision': revision,
      'syncedAt': now.toUtc().toIso8601String(),
      'sections': projected.toJson(),
    });
    state = state.copyWith(lastSync: now, revision: revision);
  }

  Future<void> _clearBase() async {
    if (_readBase() == null) return;
    await Directory('$_dir/sync').create(recursive: true);
    await _baseFile.write({'schemaVersion': 1, 'vault': '', 'vaultRevision': 0, 'sections': const <String, Object?>{}});
  }

  // ---- automatic sync ----

  void _localChanged() {
    if (_applying || !state.config.autoSync || !state.connected || state.conflicts.isNotEmpty) return;
    _schedule(const Duration(seconds: 30));
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, () {
      if (!state.config.autoSync || !state.connected) return;
      unawaited(_serial(() => _syncNow(const {}, manual: false)).then((_) {}, onError: (Object _) {}));
    });
  }
}

class _VaultKey {
  const _VaultKey(this.vault, this.kdf, this.key, this.digest);
  final String vault;
  final VaultKdf kdf;
  final Uint8List key, digest;

  _VaultKey withKey(Uint8List key) => _VaultKey(vault, kdf, key, digest);
  _VaultKey withDigest(Uint8List digest) => _VaultKey(vault, kdf, key, digest);
}

class _Base {
  const _Base(this.vault, this.revision, this.syncedAt, this.content);
  final String vault;
  final int revision;
  final DateTime syncedAt;

  /// Credentials hold digests, never values.
  final SyncContent content;
}
