import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/ai/api.dart';
import '../features/connections/api.dart';
import '../features/credentials/api.dart';
import '../features/files/api.dart';
import '../features/forwarding/api.dart';
import '../features/hosts/api.dart';
import '../features/settings/api.dart';
import '../features/snippets/api.dart';
import '../features/sync/api.dart';
import '../features/terminal/api.dart';
import '../foundation/ids.dart';
import '../foundation/portable_directory.dart';
import '../foundation/result.dart';
import '../foundation/secret.dart';

/// Settings that travel through WebDAV; everything else stays on this device (docs/WEBDAV_SYNC.md §1).
const syncedSettings = <SettingDef<Object?>>[
  SettingKeys.themeMode,
  SettingKeys.accent,
  SettingKeys.locale,
  SettingKeys.uiScale,
  SettingKeys.motion,
  SettingKeys.uiFontFamily,
  SettingKeys.uiFontSize,
  SettingKeys.terminalFontFamily,
  SettingKeys.fontSize,
  SettingKeys.scrollback,
  SettingKeys.cursorShape,
  SettingKeys.copyOnSelect,
  SettingKeys.keywordHighlight,
  SettingKeys.highlightKeywords,
  SettingKeys.rightClick,
  SettingKeys.confirmPaste,
  SettingKeys.aiTextStyle,
  SettingKeys.aiStreamOutput,
  SettingKeys.aiTaskSteps,
  SettingKeys.aiCompletionSensitivity,
  SettingKeys.aiAgentPauseSteps,
  SettingKeys.aiAgentToolBatch,
  SettingKeys.historyGhost,
  SettingKeys.completionTranslation,
  SettingKeys.completionTranslationConcurrency,
  SettingKeys.completionTranslationConfig,
  SettingKeys.connectTimeout,
  SettingKeys.keepAlive,
  SettingKeys.idleTtl,
  SettingKeys.autoReconnect,
  SettingKeys.hostView,
  SettingKeys.hostOrder,
  SettingKeys.showMonitor,
  SettingKeys.showFiles,
  SettingKeys.followTerminalDirectory,
  SettingKeys.monitorInterval,
  SettingKeys.filesDock,
  SettingKeys.confirmFileDrop,
  SettingKeys.confirmQuit,
  SettingKeys.showHidden,
  SettingKeys.transferConcurrency,
  SettingKeys.shortcuts,
  SettingKeys.snippetsCollapsedByDefault,
];

/// The app's stores as WebDAV sync content. Each section is written through its own store and queue.
class AppSyncLocal implements SyncLocal, SyncLocalProtection {
  AppSyncLocal(this._ref);

  final Ref _ref;
  final _changes = StreamController<void>.broadcast();

  void changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  void dispose() => unawaited(_changes.close());

  @override
  Stream<void> get changes => _changes.stream;

  static Object? _plain(Object? value) => jsonDecode(jsonEncode(value));

  static Map<String, Object?> _map(Object? value) => (value as Map).cast<String, Object?>();

  @override
  Future<SyncContent> export({required bool credentials}) async {
    final library = _ref.read(hostsProvider.notifier).library;
    final settings = _ref.read(settingsProvider);
    final ai = _ref.read(aiConfigurationProvider);
    if (ai.loadFailed) throw StateError('ai.json is unreadable');
    final hosts = [
      for (final h in library.hosts)
        if (!h.transient) h,
    ];
    final keys = _ref.read(keysProvider);
    final bookmarks = _ref.read(bookmarksProvider);
    final content = SyncContent({
      SyncSection.keys: {for (final k in keys) k.id: _plain(k.toJson())},
      SyncSection.groups: {for (final g in library.groups) g.id: _plain(g.toJson())},
      SyncSection.identities: {for (final i in library.identities) i.id: _plain(i.toJson())},
      SyncSection.hosts: {for (final h in hosts) h.id.value: _plain(h.toJson()..remove('lastUsed'))},
      SyncSection.defaults: {singleItem: _plain(library.defaults.toJson())},
      SyncSection.snippets: {for (final s in _ref.read(snippetsProvider)) s.id: _plain(s.toJson())},
      SyncSection.forwards: {for (final f in _ref.read(forwardsProvider)) f.rule.id.value: _plain(f.rule.toJson())},
      SyncSection.bookmarks: {
        for (final MapEntry(:key, :value) in bookmarks.entries)
          if (key != Bookmarks.local) key: [...value],
      },
      SyncSection.knownHosts: {
        for (final MapEntry(key: endpoint, value: types) in _ref.read(hostTrustProvider).entries.entries)
          for (final MapEntry(key: type, value: fingerprint) in types.entries) knownHostId(endpoint, type): fingerprint,
      },
      SyncSection.settings: {
        for (final d in syncedSettings)
          if (!translationSettingKeys.contains(d.key)) d.key: _plain(d.encode(settings.get(d))),
      },
      SyncSection.translation: {
        for (final d in syncedSettings)
          if (translationSettingKeys.contains(d.key)) d.key: _plain(d.encode(settings.get(d))),
      },
      SyncSection.localTerminals: {
        for (final p in _ref.read(localProfilesProvider)) p.id: LocalProfiles.portableJson(p),
      },
      SyncSection.localBookmarks: {
        for (final e in _ref.read(bookmarksProvider.notifier).portableLocal.entries) e.key: e.value.toJson(),
      },
      SyncSection.ai: {singleItem: _aiJson(ai)},
    }, SyncSection.values.where((s) => credentials || s != SyncSection.credentials));
    if (credentials) {
      final secrets = _ref.read(syncCredentialsProvider);
      final translation = settings.get(SettingKeys.completionTranslationConfig);
      final refs = [
        for (final h in hosts) ...[SecretRef.hostPassword(h.id), SecretRef.hostPassphrase(h.id)],
        for (final k in keys) ...[k.privateRef, k.passphraseRef],
        for (final service in ai.directory?.items ?? const <AiSupplier>[]) SecretRef.ai(service.profile.identity),
        if (translation.provider != TranslationProvider.myMemory) SecretRef.translation(translation.credentialId),
      ];
      for (final ref in refs) {
        final value = (await secrets.read(ref))?.reveal();
        if (value != null && value.isNotEmpty) content[SyncSection.credentials][ref.storageKey] = value;
      }
    }
    return content;
  }

  static Map<String, Object?> _aiJson(AiConfiguration ai) => {
    'enabled': ai.enabled,
    'profile': _plain(ai.profile?.toJson()),
    if (ai.providers != null) 'providers': _plain(ai.providers!.toJson()),
    'inlineEnabled': ai.inlineEnabled,
    'completionEnabled': ai.completionEnabled,
    'predictionEnabled': ai.predictionEnabled,
    'inlineExcludedHosts': [for (final id in ai.inlineExcludedHosts) id.value]..sort(),
    'completionExcludedHosts': [for (final id in ai.completionExcludedHosts) id.value]..sort(),
    'inlineModel': ai.inlineModel,
    'completionModel': ai.completionModel,
    'reviewModel': ai.reviewModel,
    'rules': ?ai.rules,
  };

  static AiConfiguration _aiFrom(Object? raw) {
    final json = _map(raw);
    final profile = json['profile'] == null ? null : ModelProfile.fromJson(_map(json['profile']));
    return AiConfiguration(
      enabled: json['enabled'] as bool,
      profile: profile,
      providers: AiProviders.decode(json['providers'], profile),
      inlineEnabled: json['inlineEnabled'] as bool? ?? true,
      completionEnabled: json['completionEnabled'] as bool? ?? true,
      predictionEnabled: json['predictionEnabled'] as bool? ?? false,
      inlineExcludedHosts: {for (final id in json['inlineExcludedHosts'] as List? ?? const []) HostId(id as String)},
      completionExcludedHosts: {
        for (final id in json['completionExcludedHosts'] as List? ?? const []) HostId(id as String),
      },
      inlineModel: json['inlineModel'] as String?,
      completionModel: json['completionModel'] as String?,
      reviewModel: json['reviewModel'] as String?,
      rules: json['rules'] as String?,
    );
  }

  /// Items in the order this device shows them; new ones follow in the order they came.
  static List<T> _ordered<T>(SyncItems items, T Function(Map<String, Object?> json) parse) => [
    for (final value in items.values) parse(_map(value)),
  ];

  static HostLibrary _library(SyncContent next) => HostLibrary(
    hosts: _ordered(next[SyncSection.hosts], (j) => Host.fromJson(j)),
    groups: _ordered(next[SyncSection.groups], (j) => HostGroup.fromJson(j)),
    identities: _ordered(next[SyncSection.identities], (j) => HostIdentity.fromJson(j)),
    defaults: next[SyncSection.defaults][singleItem] == null
        ? const ConnectionOverrides()
        : ConnectionOverrides.fromJson(_map(next[SyncSection.defaults][singleItem])),
  );

  static List<SshKey> _keys(SyncContent next) => _ordered(next[SyncSection.keys], (j) => SshKey.fromJson(j));

  static void _check(SyncSection section, void Function() body) {
    try {
      body();
    } on SyncLocalInvalid {
      rethrow;
    } on Object {
      throw SyncLocalInvalid(section);
    }
  }

  @override
  void validate(SyncContent next) {
    final keyIds = <String>{};
    _check(SyncSection.keys, () {
      for (final MapEntry(:key, :value) in next[SyncSection.keys].entries) {
        final k = SshKey.fromJson(_map(value));
        if (k.id != key || k.algorithm.isEmpty || k.fingerprint.isEmpty || k.publicKey.isEmpty) throw StateError(key);
        keyIds.add(k.id);
      }
    });
    _check(SyncSection.hosts, () {
      for (final section in [SyncSection.hosts, SyncSection.groups, SyncSection.identities]) {
        for (final MapEntry(:key, :value) in next[section].entries) {
          if (_map(value)['id'] != key) throw StateError(key);
        }
      }
      final library = _library(next)..validate();
      if (!keyIds.containsAll(library.keyIds)) throw StateError('missing key');
      final current = _ref.read(hostsProvider.notifier).library;
      if (library.normalized().routeProblems().difference(current.routeProblems()).isNotEmpty) {
        throw StateError('route');
      }
    });
    _check(SyncSection.snippets, () {
      for (final MapEntry(:key, :value) in next[SyncSection.snippets].entries) {
        final s = Snippet.fromJson(_map(value))..validate();
        if (s.id != key) throw StateError(key);
      }
    });
    _check(SyncSection.forwards, () {
      for (final MapEntry(:key, :value) in next[SyncSection.forwards].entries) {
        if (ForwardRule.fromJson(_map(value)).id.value != key) throw StateError(key);
      }
    });
    _check(SyncSection.bookmarks, () {
      for (final value in next[SyncSection.bookmarks].values) {
        if (value is! List || value.any((p) => p is! String || p.isEmpty)) throw StateError('bookmark');
      }
    });
    _check(SyncSection.knownHosts, () {
      for (final MapEntry(:key, :value) in next[SyncSection.knownHosts].entries) {
        if (splitKnownHostId(key) == null || value is! String || value.isEmpty) throw StateError('known host');
      }
    });
    _check(SyncSection.settings, () {
      for (final d in syncedSettings) {
        final items = next[_settingsSection(d.key)];
        if (items.containsKey(d.key) && !d.accepts(items[d.key])) throw StateError(d.key);
      }
    });
    _check(SyncSection.ai, () {
      if (next[SyncSection.ai][singleItem] case final raw?) {
        final ai = _aiFrom(raw);
        if (ai.enabled && ai.profile == null) throw StateError('ai');
      }
    });
    _check(SyncSection.localTerminals, () {
      for (final entry in next[SyncSection.localTerminals].entries) {
        if (LocalProfiles.parsePortable(_map(entry.value)).id != entry.key) throw const FormatException('profile ID');
      }
    });
    _check(SyncSection.localBookmarks, () {
      for (final entry in next[SyncSection.localBookmarks].entries) {
        if (PortableDirectory.fromJson(entry.value).id != entry.key) throw const FormatException('bookmark ID');
      }
    });
    _check(SyncSection.credentials, () {
      for (final MapEntry(:key, :value) in next[SyncSection.credentials].entries) {
        if (SecretRef.synced(key) == null || value is! String || value.isEmpty) throw StateError('credential');
      }
    });
  }

  static SyncSection _settingsSection(String key) =>
      translationSettingKeys.contains(key) ? SyncSection.translation : SyncSection.settings;

  @override
  Future<Map<SyncSection, Set<String>>> protectedOwners(
    SyncContent current,
    SyncContent next, {
    required bool credentials,
  }) async {
    final access = _ref.read(syncCredentialsProvider);
    final protected = <SyncSection, Set<String>>{};
    if (next.present.contains(SyncSection.hosts)) {
      for (final id in current[SyncSection.hosts].keys.where((id) => !next[SyncSection.hosts].containsKey(id))) {
        final host = Host.fromJson(_map(current[SyncSection.hosts][id]));
        if (await access.hasHostSecrets(host.id, host.proxy?.key ?? '', includeSynced: !credentials)) {
          (protected[SyncSection.hosts] ??= {}).add(id);
        }
      }
    }
    if (!credentials && next.present.contains(SyncSection.keys)) {
      for (final id in current[SyncSection.keys].keys.where((id) => !next[SyncSection.keys].containsKey(id))) {
        if (await access.read(SecretRef.privateKey(id)) != null ||
            await access.read(SecretRef.keyPassphrase(id)) != null) {
          (protected[SyncSection.keys] ??= {}).add(id);
        }
      }
    }
    return protected;
  }

  @override
  Set<String> referencedKeys(SyncContent content) => _library(content).keyIds;

  @override
  void validateRemote(SyncContent current, SyncContent next) {
    _check(SyncSection.hosts, () {
      final library = _library(next)..validate();
      if (!next[SyncSection.keys].keys.toSet().containsAll(library.keyIds)) {
        throw const SyncDependencyMissing(SyncSection.hosts);
      }
      if (library.normalized().routeProblems().difference(_library(current).normalized().routeProblems()).isNotEmpty) {
        throw const FormatException('routes');
      }
    });
    final hosts = next[SyncSection.hosts];
    for (final section in [SyncSection.forwards, SyncSection.bookmarks]) {
      _check(section, () {
        for (final entry in next[section].entries) {
          final id = section == SyncSection.bookmarks
              ? entry.key
              : ForwardRule.fromJson(_map(entry.value)).hostId.value;
          if (!hosts.containsKey(id) &&
              (current[SyncSection.hosts].containsKey(id) ||
                  canonicalJson(current[section][entry.key]) != canonicalJson(entry.value))) {
            throw SyncDependencyMissing(section, id: entry.key);
          }
        }
      });
    }
    final aiItem = next[SyncSection.ai][singleItem];
    late final aiOwners = aiItem == null
        ? null
        : _aiFrom(aiItem).directory?.items.map((s) => s.profile.identity).toSet();
    String? translationOwner() {
      final items = next[SyncSection.translation];
      if (!items.containsKey(SettingKeys.completionTranslationConfig.key)) return null;
      final config = SettingKeys.completionTranslationConfig.decode(items[SettingKeys.completionTranslationConfig.key]);
      return config.provider == TranslationProvider.myMemory ? null : config.credentialId;
    }

    _check(SyncSection.credentials, () {
      for (final id in next[SyncSection.credentials].keys) {
        if (current[SyncSection.credentials].containsKey(id)) continue;
        final parts = id.split('/');
        if (parts.length != 3 ||
            !(switch (parts.first) {
              'host' => hosts.containsKey(parts[1]),
              'key' => next[SyncSection.keys].containsKey(parts[1]),
              'ai' => aiOwners?.contains(Uri.decodeComponent(parts[1])) == true,
              'translation' => translationOwner() == Uri.decodeComponent(parts[1]),
              _ => false,
            })) {
          throw SyncDependencyMissing(SyncSection.credentials, id: id);
        }
      }
    });
  }

  @override
  Future<void> apply(
    SyncContent current,
    SyncContent next, {
    required bool credentials,
    bool deleteCredentials = true,
  }) async {
    bool differs(SyncSection s) => canonicalJson(current[s]) != canonicalJson(next[s]);
    final keys = _ref.read(keysProvider.notifier);
    final keysChanged = differs(SyncSection.keys);
    // Keys first, so no host ever names a key this device does not list; removed ones go after the hosts.
    if (keysChanged) await keys.upsertSynced(_keys(next));
    if ([SyncSection.groups, SyncSection.identities, SyncSection.hosts, SyncSection.defaults].any(differs)) {
      await _ref.read(hostsProvider.notifier).replaceSynced(_library(next));
    }
    if (keysChanged) await keys.removeSynced(next[SyncSection.keys].keys.toSet());
    if (differs(SyncSection.snippets)) {
      await _ref
          .read(snippetsProvider.notifier)
          .replaceSynced(_ordered(next[SyncSection.snippets], (j) => Snippet.fromJson(j)));
    }
    if (differs(SyncSection.forwards)) {
      await _ref
          .read(forwardsProvider.notifier)
          .replaceSynced(_ordered(next[SyncSection.forwards], (j) => ForwardRule.fromJson(j)));
    }
    if (differs(SyncSection.bookmarks)) {
      await _ref.read(bookmarksProvider.notifier).replaceSynced({
        for (final MapEntry(:key, :value) in next[SyncSection.bookmarks].entries) key: (value as List).cast<String>(),
      });
    }
    if (differs(SyncSection.knownHosts)) await _applyKnownHosts(current, next);
    if (differs(SyncSection.localTerminals)) {
      await _ref
          .read(localProfilesProvider.notifier)
          .replaceSynced(_ordered(next[SyncSection.localTerminals], LocalProfiles.parsePortable));
    }
    if (differs(SyncSection.localBookmarks)) {
      await _ref.read(bookmarksProvider.notifier).replacePortable({
        for (final e in next[SyncSection.localBookmarks].entries) e.key: PortableDirectory.fromJson(e.value),
      });
    }
    if (differs(SyncSection.settings) || differs(SyncSection.translation)) {
      final patch = <String, Object?>{};
      for (final d in syncedSettings) {
        final section = _settingsSection(d.key);
        final items = next[section];
        if (items.containsKey(d.key) && canonicalJson(items[d.key]) != canonicalJson(current[section][d.key])) {
          patch[d.key] = items[d.key];
        }
      }
      if (patch.isNotEmpty) {
        final result = await _ref.read(settingsProvider.notifier).patch(patch);
        if (result is Err) throw const SyncLocalInvalid(SyncSection.settings);
      }
    }
    if (differs(SyncSection.ai)) {
      if (next[SyncSection.ai][singleItem] case final raw?) {
        await _ref.read(aiConfigurationProvider.notifier).replaceSynced(_aiFrom(raw));
      }
    }
    if (credentials && differs(SyncSection.credentials)) {
      final secrets = _ref.read(syncCredentialsProvider);
      final items = next[SyncSection.credentials], before = current[SyncSection.credentials];
      for (final MapEntry(:key, :value) in items.entries) {
        if (before[key] != value) await secrets.write(SecretRef.synced(key)!, Secret(value as String));
      }
      if (deleteCredentials) {
        for (final key in before.keys) {
          if (!items.containsKey(key)) await secrets.delete(SecretRef.synced(key)!);
        }
      }
    }
  }

  @override
  String label(SyncSection section, String id, Object? value) {
    final json = value is Map ? value.cast<String, Object?>() : const <String, Object?>{};
    String text(String key) => json[key] is String ? json[key] as String : '';
    String host(String hostId) => _ref.read(hostsProvider.notifier).byId(HostId(hostId))?.title ?? hostId;
    String key(String keyId) => _ref.read(keysProvider).where((k) => k.id == keyId).firstOrNull?.label ?? keyId;
    final named = switch (section) {
      SyncSection.hosts => text('label').isNotEmpty ? text('label') : '${text('username')}@${text('address')}',
      SyncSection.groups => text('name'),
      SyncSection.identities || SyncSection.snippets || SyncSection.localTerminals => text('label'),
      SyncSection.keys => text('label').isNotEmpty ? text('label') : text('algorithm'),
      SyncSection.forwards => text('label').isNotEmpty ? text('label') : '${json['listenPort'] ?? ''}',
      SyncSection.bookmarks => host(id),
      SyncSection.credentials => switch (id.split('/')) {
        ['host', final owner, final field] => '${host(owner)} · $field',
        ['key', final owner, final field] => '${key(owner)} · $field',
        ['ai', ...] => 'AI',
        [final kind, ...] => kind,
        _ => id,
      },
      SyncSection.ai || SyncSection.defaults => '',
      SyncSection.localBookmarks => text('path'),
      SyncSection.knownHosts || SyncSection.settings || SyncSection.translation => id,
    };
    return named.isEmpty ? id : named;
  }

  /// Additions never replace a saved key; removals only take the exact fingerprint another device forgot.
  Future<void> _applyKnownHosts(SyncContent current, SyncContent next) async {
    final before = current[SyncSection.knownHosts], after = next[SyncSection.knownHosts];
    Map<String, Map<String, String>> group(Iterable<MapEntry<String, Object?>> entries) {
      final out = <String, Map<String, String>>{};
      for (final MapEntry(:key, :value) in entries) {
        final (endpoint, type) = splitKnownHostId(key)!;
        (out[endpoint] ??= {})[type] = value as String;
      }
      return out;
    }

    final trust = _ref.read(hostTrustProvider);
    final added = group(after.entries.where((e) => !before.containsKey(e.key)));
    final removed = group(before.entries.where((e) => !after.containsKey(e.key)));
    if (added.isNotEmpty) await trust.importKeys(added);
    if (removed.isNotEmpty) await trust.forgetSynced(removed);
  }
}
