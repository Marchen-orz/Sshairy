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
  newer,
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
  server,
}

class SyncError implements Exception {
  const SyncError(this.failure, {this.certificate});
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
  });

  final WebDavConfig config;
  final bool running;
  final DateTime? lastSync;
  final int? revision;
  final SyncError? error;

  /// Left by an automatic sync for the user to decide.
  final List<SyncConflict> conflicts;

  bool get connected => config.configured && config.vault != null;

  SyncStatus copyWith({
    WebDavConfig? config,
    bool? running,
    DateTime? lastSync,
    int? revision,
    SyncError? Function()? error,
    List<SyncConflict>? conflicts,
  }) => SyncStatus(
    config: config ?? this.config,
    running: running ?? this.running,
    lastSync: lastSync ?? this.lastSync,
    revision: revision ?? this.revision,
    error: error == null ? this.error : error(),
    conflicts: conflicts ?? this.conflicts,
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

  static void _validateConfig(Map<String, dynamic> json) {
    if (json['url'] is! String || json['folder'] is! String) throw const FormatException('invalid webdav config');
  }

  static void _validateBase(Map<String, dynamic> json) {
    if (json['vault'] is! String || json['revision'] is! int || json['content'] is! Map) {
      throw const FormatException('invalid sync base');
    }
  }

  @override
  SyncStatus build() {
    WebDavConfig config;
    try {
      config = WebDavConfig.fromJson(_configFile.read() ?? const {});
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

  /// Checks the draft against the server; true when a vault is already there.
  Future<bool> probe(WebDavDraft draft) => _guard(() async {
    final remote = _open(draft.config, draft.password);
    try {
      await remote.ensureFolder();
      return await remote.get(currentVault) != null;
    } finally {
      remote.close();
    }
  });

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
        final content = await _export(config);
        await remote.put(currentVault, _seal(unlocked, 1, content), ifNoneMatch: true);
        await _saveConnection(draft, config, unlocked);
        await _saveBase(unlocked, 1, content, config.credentials);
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
      _saveConfig(state.config.copyWith(pinnedCertificate: () => fingerprint));

  Future<void> disconnect() => _serial(() async {
    _timer?.cancel();
    final vault = state.config.vault;
    if (vault != null) await _secrets.clearVaultKey(vault);
    await _secrets.clearWebDavPassword();
    await _clearBase();
    await _saveConfig(const WebDavConfig());
    state = SyncStatus(config: state.config);
  });

  Future<void> setAutoSync(bool value) async {
    await _saveConfig(state.config.copyWith(autoSync: value));
    _timer?.cancel();
    if (value && state.connected) _schedule(const Duration(seconds: 5));
  }

  /// Turning credentials off can also remove the ones already in the vault, at the next sync.
  Future<void> setCredentials(bool value, {bool purge = false}) async {
    await _saveConfig(state.config.copyWith(credentials: value, purgeCredentials: !value && purge));
    if (state.connected && (value || purge)) unawaited(sync().then((_) {}, onError: (Object _) {}));
  }

  // ---- syncing ----

  /// Syncs now. Returns the conflicts still undecided; [choices] decides them by [SyncConflict.key].
  Future<List<SyncConflict>> sync({Map<String, SyncSide> choices = const {}}) =>
      _serial(() => _syncNow(choices, manual: true));

  Future<List<SyncConflict>> _syncNow(Map<String, SyncSide> choices, {required bool manual}) async {
    _timer?.cancel();
    state = state.copyWith(running: true, error: () => null);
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
    } on SyncError catch (error) {
      state = state.copyWith(running: false, error: () => error);
      if (state.config.autoSync && _retryable(error.failure)) {
        _schedule(const [Duration(minutes: 1), Duration(minutes: 5), Duration(minutes: 15)][_failures.clamp(0, 2)]);
        _failures++;
      }
      rethrow;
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
        if (file == null) {
          // The vault file went away: put this device's data back under the same key.
          final content = await _export(config);
          final revision = (base?.revision ?? 0) + 1;
          try {
            await remote.put(currentVault, _seal(unlocked, revision, content), ifNoneMatch: true);
          } on WebDavException catch (e) {
            if (e.error == WebDavError.conflict) continue;
            rethrow;
          }
          await _saveBase(unlocked, revision, content, config.credentials);
          return const [];
        }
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
        final next = merge.content;
        try {
          _local.validate(next);
        } on SyncLocalInvalid {
          throw const SyncError(SyncFailure.localInvalid);
        }
        await _apply(local, next, config);
        if (payload.content.sameAs(next)) {
          await _saveBase(key, envelope.revision, next, config.credentials);
          await _finishPurge(config);
          return const [];
        }
        final revision = envelope.revision + 1;
        if (!await _replace(remote, file, envelope.revision, _seal(key, revision, next))) {
          // The local stores already hold the merge; what the server had is now the common ancestor.
          base = _Base(config.vault!, envelope.revision, DateTime.now(), _project(payload.content, key), true);
          continue;
        }
        await _saveBase(key, revision, next, config.credentials);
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
    final l = local.copy();
    // A device without credentials hands the vault's back untouched, so nobody reads them as deleted.
    if (!config.credentials) l.sections[SyncSection.credentials] = Map.of(remote[SyncSection.credentials]);
    final b = base?.content.copy();
    // The first sync with credentials on only adds, and so does one after another device emptied them from the
    // vault: an empty base never turns a missing credential into a deletion of this device's copy.
    if (b != null && config.credentials && (!base!.credentials || remote[SyncSection.credentials].isEmpty)) {
      b.sections[SyncSection.credentials] = {};
    }
    final merge = mergeSync(
      base: b,
      local: l,
      remote: remote,
      project: (section, value) => section == SyncSection.credentials ? credentialDigest(key.digest, value) : value,
      choices: choices,
    );
    if (config.purgeCredentials) merge.content[SyncSection.credentials].clear();
    pruneCredentials(merge.content);
    return merge;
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

  /// Keeps the version being replaced in history, then writes [text] only if the server still has [file].
  Future<bool> _replace(VaultRemote remote, WebDavFile file, int oldRevision, String text) async {
    String? match = file.etag;
    if (match == null) {
      // Without an ETag compare the content again; a short race window remains (docs/WEBDAV_SYNC.md §3).
      final again = await remote.get(currentVault);
      if (again?.text != file.text) return false;
    }
    await remote.put(_historyFile(oldRevision, DateTime.now()), file.text);
    try {
      await remote.put(currentVault, text, ifMatch: match);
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
        final kdf = ref.read(vaultKdfProvider)();
        final next = _VaultKey(envelope.vault, kdf, await deriveVaultKey(passphrase, kdf), payload.digestKey);
        final revision = envelope.revision + 1;
        if (!await _replace(remote, file, envelope.revision, _seal(next, revision, payload.content))) {
          throw const SyncError(SyncFailure.busy);
        }
        await _storeKey(next);
        await _saveBase(next, revision, payload.content, _readBase()?.credentials ?? config.credentials);
      } finally {
        remote.close();
      }
    });
  });

  /// Replaces the vault with this device's data under a new passphrase; older versions stay in history.
  Future<void> rebuild(String passphrase) => _serial(() async {
    _checkPassphrase(passphrase);
    await _guard(() async {
      final config = state.config;
      final remote = _open(config, await _password());
      try {
        await remote.ensureFolder();
        final kdf = ref.read(vaultKdfProvider)();
        final next = _VaultKey(newVaultId(), kdf, await deriveVaultKey(passphrase, kdf), randomBytes(32));
        final updated = config.copyWith(vault: () => next.vault, purgeCredentials: false);
        final content = await _export(updated);
        final file = await remote.get(currentVault);
        var revision = 1;
        if (file == null) {
          await remote.put(currentVault, _seal(next, revision, content), ifNoneMatch: true);
        } else {
          final old = _revisionOf(file.text);
          revision = old + 1;
          if (!await _replace(remote, file, old, _seal(next, revision, content))) {
            throw const SyncError(SyncFailure.busy);
          }
        }
        if (config.vault case final vault?) await _secrets.clearVaultKey(vault);
        await _storeKey(next);
        await _saveConfig(updated);
        await _saveBase(next, revision, content, updated.credentials);
      } finally {
        remote.close();
      }
    });
  });

  /// The current version first, then history from newest.
  Future<List<VaultVersion>> versions() => _guard(() async {
    final config = state.config;
    final remote = _open(config, await _password());
    try {
      final current = await remote.get(currentVault);
      return [
        if (current != null) VaultVersion(currentVault, _revisionOf(current.text), _decode(current.text).createdAt),
        ..._parseHistory(await remote.list('history/')),
      ];
    } finally {
      remote.close();
    }
  });

  /// Decrypts one version. Throws [SyncFailure.passphrase] when it was saved under another passphrase; pass that one.
  Future<VaultSummary> inspect(VaultVersion version, {String? passphrase}) => _guard(() async {
    final payload = await _openVersion(version, passphrase);
    return VaultSummary(payload.device, payload.savedAt, {
      for (final s in SyncSection.values)
        if (s != SyncSection.credentials || state.config.credentials) s: payload.content.count(s),
    });
  });

  /// Replaces this device's synced data with [version] and uploads it as a new revision (docs/WEBDAV_SYNC.md §5).
  Future<void> restore(VaultVersion version, {String? passphrase}) => _serial(() async {
    await _guard(() async {
      final config = state.config;
      final restored = (await _openVersion(version, passphrase)).content;
      final unlocked = await _storedKey(config);
      final remote = _open(config, await _password());
      try {
        await remote.ensureFolder();
        for (var attempt = 0; attempt < 3; attempt++) {
          final file = await remote.get(currentVault) ?? (throw const SyncError(SyncFailure.vaultChanged));
          final envelope = _decode(file.text);
          if (envelope.vault != config.vault) throw const SyncError(SyncFailure.vaultChanged);
          if (envelope.kdf.saltText != unlocked.kdf.saltText) throw const SyncError(SyncFailure.passphrase);
          final key = unlocked.withDigest(_openPayload(envelope, unlocked.key).digestKey);
          final next = restored.copy();
          pruneCredentials(next);
          try {
            _local.validate(next);
          } on SyncLocalInvalid {
            throw const SyncError(SyncFailure.localInvalid);
          }
          await _apply(await _export(config), next, config, deleteCredentials: false);
          final revision = envelope.revision + 1;
          if (await _replace(remote, file, envelope.revision, _seal(key, revision, next))) {
            await _saveBase(key, revision, next, config.credentials);
            return;
          }
        }
        throw const SyncError(SyncFailure.busy);
      } finally {
        remote.close();
      }
    });
  });

  Future<VaultPayload> _openVersion(VaultVersion version, String? passphrase) async {
    final config = state.config;
    final remote = _open(config, await _password());
    try {
      final name = version.current ? currentVault : 'history/${version.name}';
      final file = await remote.get(name) ?? (throw const SyncError(SyncFailure.damaged));
      final envelope = _decode(file.text);
      Uint8List? key;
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
      throw SyncError(e.reason == 'newer' ? SyncFailure.newer : SyncFailure.damaged);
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

  int _revisionOf(String text) {
    try {
      return VaultEnvelope.decode(text).revision;
    } on VaultFormatException {
      return 0;
    }
  }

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
    if (old != null && old != key.vault) await _secrets.clearVaultKey(old);
    await _secrets.saveWebDavPassword(Secret(draft.password));
    await _storeKey(key);
    await _saveConfig(config);
    state = state.copyWith(error: () => null, conflicts: const []);
  }

  Future<void> _saveConfig(WebDavConfig config) async {
    await _configFile.write({'schemaVersion': 1, ...config.toJson()});
    state = state.copyWith(config: config);
  }

  _Base? _readBase() {
    try {
      final json = _baseFile.read();
      if (json == null) return null;
      return _Base(
        json['vault'] as String,
        json['revision'] as int,
        DateTime.tryParse(json['syncedAt'] as String? ?? '') ?? DateTime.utc(1970),
        SyncContent.fromJson((json['content'] as Map).cast<String, Object?>()),
        json['credentials'] as bool? ?? false,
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

  Future<void> _saveBase(_VaultKey key, int revision, SyncContent content, bool credentials) async {
    final now = DateTime.now();
    await Directory('$_dir/sync').create(recursive: true);
    await _baseFile.write({
      'schemaVersion': 1,
      'vault': key.vault,
      'revision': revision,
      'syncedAt': now.toUtc().toIso8601String(),
      'credentials': credentials,
      'content': _project(content, key).toJson(),
    });
    state = state.copyWith(lastSync: now, revision: revision);
  }

  Future<void> _clearBase() async {
    if (_readBase() == null) return;
    await Directory('$_dir/sync').create(recursive: true);
    await _baseFile.write({'schemaVersion': 1, 'vault': '', 'revision': 0, 'content': const <String, Object?>{}});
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
  const _Base(this.vault, this.revision, this.syncedAt, this.content, this.credentials);
  final String vault;
  final int revision;
  final DateTime syncedAt;

  /// Credentials hold digests, never values.
  final SyncContent content;
  final bool credentials;
}
