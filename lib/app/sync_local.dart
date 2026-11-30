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
import '../foundation/ids.dart';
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
  SettingKeys.aiTaskSteps,
  SettingKeys.aiCompletionDelay,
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
  SettingKeys.confirmQuit,
  SettingKeys.showHidden,
  SettingKeys.transferConcurrency,
  SettingKeys.shortcuts,
];

/// The app's stores as WebDAV sync content. Each section is written through its own store and queue.
class AppSyncLocal implements SyncLocal {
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
    final content = SyncContent({
      SyncSection.keys: {for (final k in keys) k.id: _plain(k.toJson())},
      SyncSection.groups: {for (final g in library.groups) g.id: _plain(g.toJson())},
      SyncSection.identities: {for (final i in library.identities) i.id: _plain(i.toJson())},
      SyncSection.hosts: {for (final h in hosts) h.id.value: _plain(h.toJson()..remove('lastUsed'))},
      SyncSection.defaults: {singleItem: _plain(library.defaults.toJson())},
      SyncSection.snippets: {for (final s in _ref.read(snippetsProvider)) s.id: _plain(s.toJson())},
      SyncSection.forwards: {for (final f in _ref.read(forwardsProvider)) f.rule.id.value: _plain(f.rule.toJson())},
      SyncSection.bookmarks: {
        for (final MapEntry(:key, :value) in _ref.read(bookmarksProvider).entries)
          if (key != Bookmarks.local) key: [...value],
      },
      SyncSection.knownHosts: {
        for (final MapEntry(key: endpoint, value: types) in _ref.read(hostTrustProvider).entries.entries)
          for (final MapEntry(key: type, value: fingerprint) in types.entries) knownHostId(endpoint, type): fingerprint,
      },
      SyncSection.settings: {for (final d in syncedSettings) d.key: _plain(d.encode(settings.get(d)))},
      SyncSection.ai: {singleItem: _aiJson(ai)},
    });
    if (credentials) {
      final secrets = _ref.read(syncCredentialsProvider);
      final translation = settings.get(SettingKeys.completionTranslationConfig);
      final refs = [
        for (final h in hosts) ...[SecretRef.hostPassword(h.id), SecretRef.hostPassphrase(h.id)],
        for (final k in keys) ...[k.privateRef, k.passphraseRef],
        if (ai.profile case final profile?) SecretRef.ai(profile.identity),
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
    'inlineEnabled': ai.inlineEnabled,
    'completionEnabled': ai.completionEnabled,
    'predictionEnabled': ai.predictionEnabled,
    'inlineExcludedHosts': [for (final id in ai.inlineExcludedHosts) id.value]..sort(),
    'completionExcludedHosts': [for (final id in ai.completionExcludedHosts) id.value]..sort(),
    'inlineModel': ai.inlineModel,
    'completionModel': ai.completionModel,
    'reviewModel': ai.reviewModel,
  };

  static AiConfiguration _aiFrom(Object? raw) {
    final json = _map(raw);
    final profile = json['profile'];
    return AiConfiguration(
      enabled: json['enabled'] as bool,
      profile: profile == null ? null : ModelProfile.fromJson(_map(profile)),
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
        final items = next[SyncSection.settings];
        if (items.containsKey(d.key) && !d.accepts(items[d.key])) throw StateError(d.key);
      }
    });
    _check(SyncSection.ai, () {
      if (next[SyncSection.ai][singleItem] case final raw?) {
        final ai = _aiFrom(raw);
        if (ai.enabled && ai.profile == null) throw StateError('ai');
      }
    });
    _check(SyncSection.credentials, () {
      for (final MapEntry(:key, :value) in next[SyncSection.credentials].entries) {
        if (SecretRef.synced(key) == null || value is! String || value.isEmpty) throw StateError('credential');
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
    if (differs(SyncSection.settings)) {
      final items = next[SyncSection.settings], before = current[SyncSection.settings];
      final patch = {
        for (final d in syncedSettings)
          if (items.containsKey(d.key) && canonicalJson(items[d.key]) != canonicalJson(before[d.key]))
            d.key: items[d.key],
      };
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
      SyncSection.identities || SyncSection.snippets => text('label'),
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
      SyncSection.knownHosts || SyncSection.settings => id,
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
