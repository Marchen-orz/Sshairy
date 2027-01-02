import 'dart:io' show Platform;
import 'dart:math' show max;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';

import '../features/ai/api.dart';
import '../features/connections/api.dart';
import '../features/capabilities/api.dart';
import '../features/credentials/api.dart';
import '../features/hosts/api.dart';
import '../features/files/api.dart';
import '../features/forwarding/api.dart';
import '../features/link/api.dart';
import '../features/monitor/api.dart';
import '../features/settings/api.dart';
import '../features/snippets/api.dart';
import '../features/sync/api.dart';
import '../features/terminal/api.dart';
import '../features/workspace/api.dart';
import '../foundation/audit_log.dart';
import '../foundation/ids.dart';
import '../platform/device_form_factor.dart';
import 'ai_backend.dart';
import 'ai_resources.dart';
import 'ai_terminal_history.dart';
import 'ai_terminal_hosts.dart';
import 'link_bridge.dart';
import 'sync_local.dart';
import 'capabilities/ai.dart';
import 'capabilities/hosts.dart';
import 'capabilities/host_library.dart';
import 'capabilities/credentials.dart';
import 'capabilities/workspace.dart';
import 'capabilities/files.dart';
import 'capabilities/local_files.dart';
import 'capabilities/settings.dart';
import 'capabilities/snippets.dart';
import 'capabilities/forwarding.dart';
import 'mcp/settings.dart';
import '../design/interface_style.dart';

Iterable<SecretRef> _routeSecrets(Host host) sync* {
  final policy = host.policy;
  if (policy.usesPassword) yield host.passwordRef;
  if (policy.usesKey) {
    if (policy.keyId case final id?) {
      yield SecretRef.privateKey(id);
      yield SecretRef.keyPassphrase(id);
    } else {
      yield host.passphraseRef;
    }
  }
  if (host.jumpHostId == null && host.proxy != null) yield host.proxyRef;
}

/// The composition root: the one place that knows every feature and registers what each one offers.
List<Override> appOverrides() => [
  aiTerminalHostsProvider.overrideWith(
    (ref) => aiTerminalHosts(ref.watch(hostsProvider), ref.watch(hostSystemsProvider)),
  ),
  agentTerminalHistoryProvider.overrideWith(
    (ref) =>
        WorkspaceTerminalHistoryReader(() => ref.read(workspaceProvider), () => ref.read(terminalSessionsProvider)),
  ),
  agentResourceReaderProvider.overrideWith(
    (ref) => AppAgentResources(
      workspace: () => ref.read(workspaceProvider),
      sessions: () => ref.read(terminalSessionsProvider),
      forwards: () => ref.read(forwardsProvider),
      forwardBinding: (id) => ref.read(forwardsProvider.notifier).resourceBinding(id),
      transfers: () => ref.read(transfersProvider).where((t) => !t.sessionOnly).toList(),
      transferBinding: (id) => ref.read(transfersProvider.notifier).resourceBinding(id),
      hosts: () => ref.read(hostsProvider),
      hostRevision: () => ref.read(hostsProvider.notifier).revision,
    ),
  ),
  agentFocusedHostProvider.overrideWith((ref) {
    final tab = ref.watch(workspaceProvider).activeTab;
    final sessions = ref.watch(terminalSessionsProvider);
    final session = tab == null ? null : sessions[tab.layout.focusedLeaf.session];
    if (session == null) return null;
    if (session.isLocal) return isDesktopPlatform ? localAgentHostId : null;
    final host = session.sshHost;
    return host == null || host.transient ? null : host.id;
  }),
  agentTerminalFillProvider.overrideWith((ref) {
    final tab = ref.watch(workspaceProvider).activeTab;
    final session = tab == null ? null : ref.watch(terminalSessionsProvider)[tab.layout.focusedLeaf.session];
    if (session == null) return null;
    return (text) async {
      final confirm = ref.read(terminalInsertUiProvider).confirm;
      if (confirm == null) return;
      await session.insert(
        text,
        confirm: confirm,
        confirmMultiline: ref.read(settingsProvider).get(SettingKeys.confirmPaste),
      );
    };
  }),
  agentConversationRoutesProvider.overrideWith((ref) {
    var bindings = <HostId, ({String signature, String session, List<Host> route})>{};
    final localSession = newId();
    // Observe every saved snapshot so changing a route back cannot revive an old grant.
    ref.listen(hostsProvider, (_, hosts) {
      final previous = bindings;
      bindings = {};
      for (final route in aiTerminalRoutes(hosts)) {
        final id = route.first.id;
        final signature = routeSignature(route);
        final old = previous[id];
        bindings[id] = (
          signature: signature,
          session: old != null && old.signature == signature ? old.session : newId(),
          route: route,
        );
      }
    }, fireImmediately: true);
    return () {
      final trust = ref.read(hostTrustProvider);
      final credentials = ref.read(connectionCredentialsProvider);
      final hasLocal =
          isDesktopPlatform && !bindings.containsKey(localAgentHostId) && ref.read(localShellsProvider).isNotEmpty;
      return {
        if (hasLocal)
          localAgentHostId: conversationRouteFingerprint(
            'local:${Platform.operatingSystem}:${Platform.localHostname}',
            trustRevision: 0,
            credentialRevision: 0,
            securitySession: localSession,
          ),
        for (final entry in bindings.entries)
          entry.key: conversationRouteFingerprint(
            entry.value.signature,
            // Each store stamps changes monotonically, so any new change on the route raises its maximum.
            trustRevision: entry.value.route.map((h) => trust.revisionFor(h.address, h.port)).reduce(max),
            credentialRevision: entry.value.route.expand(_routeSecrets).map(credentials.revisionFor).fold(0, max),
            securitySession: entry.value.session,
          ),
      };
    };
  }),
  terminalAiServiceProvider.overrideWith((ref) => ref.watch(aiTerminalServiceProvider)),
  agentBackendProvider.overrideWith(
    (ref) => SshAgentBackend(
      ref.read(connectionManagerProvider),
      () => ref.read(hostsProvider),
      systems: () => ref.read(hostSystemsProvider),
      localShells: isDesktopPlatform ? () => ref.read(localShellsProvider) : null,
      focusedLocalShell: isDesktopPlatform
          ? () {
              final tab = ref.read(workspaceProvider).activeTab;
              if (tab == null) return null;
              return ref.read(terminalSessionsProvider)[tab.layout.focusedLeaf.session]?.localShell?.kind;
            }
          : null,
    ),
  ),
  configStoresProvider.overrideWith(
    (ref) => [
      ConfigStore((l) => l.hosts, () => ref.read(hostsProvider.notifier).storage, () => ref.invalidate(hostsProvider)),
      ConfigStore(
        (l) => l.localTerminals,
        () => ref.read(localProfilesProvider.notifier).storage,
        () => ref.invalidate(localProfilesProvider),
      ),
      ConfigStore(
        (l) => l.snippets,
        () => ref.read(snippetsProvider.notifier).storage,
        () => ref.invalidate(snippetsProvider),
      ),
      ConfigStore(
        (l) => l.settings,
        () => ref.read(settingsProvider.notifier).storage,
        () => ref.invalidate(settingsProvider),
      ),
    ],
  ),
  settingsSectionsProvider.overrideWith(
    (ref) => [
      SettingsSection(
        (l) => l.aiConfigTitle,
        (_) => const AiSettings(),
        id: SettingsSectionId.ai,
        icon: AppIcons.auto_awesome_outlined,
      ),
      if (isDesktopPlatform)
        SettingsSection(
          (l) => l.mcpTitle,
          (_) => const McpSettings(),
          id: SettingsSectionId.mcp,
          icon: AppIcons.extension_outlined,
        ),
      SettingsSection(
        (l) => l.translationService,
        (_) => TranslationSettings(
          credentials: ref.read(translationCredentialsProvider),
          onCredentialsChanged: () => ref.invalidate(completionTranslationsProvider),
        ),
        id: SettingsSectionId.translation,
        icon: AppIcons.translate_outlined,
      ),
      if (isDesktopPlatform)
        SettingsSection(
          (l) => l.backupTitle,
          (_) => const BackupSettings(),
          id: SettingsSectionId.backup,
          icon: AppIcons.import_export,
        ),
      SettingsSection(
        (l) => l.syncTitle,
        (_) => const SyncSettings(),
        id: SettingsSectionId.sync,
        icon: AppIcons.cloud_sync_outlined,
      ),
    ],
  ),
  syncLocalProvider.overrideWith((ref) {
    final local = AppSyncLocal(ref);
    void changed(Object? _, Object? _) => local.changed();
    ref.listen(hostsProvider, changed);
    ref.listen(keysProvider, changed);
    ref.listen(snippetsProvider, changed);
    ref.listen(bookmarksProvider.select(canonicalJson), changed);
    ref.listen(localProfilesProvider, changed);
    ref.listen(aiConfigurationProvider, changed);
    ref.listen(
      forwardsProvider.select((forwards) => canonicalJson([for (final f in forwards) f.rule.toJson()])),
      changed,
    );
    ref.listen(
      settingsProvider.select((s) => canonicalJson([for (final d in syncedSettings) d.encode(s.get(d))])),
      changed,
    );
    ref.onDispose(local.dispose);
    return local;
  }),
  linkDesktopBridgeProvider.overrideWith((ref) {
    final bridge = AppLinkDesktopBridge(ref);
    ref.onDispose(bridge.dispose);
    return bridge;
  }),
  linkMobileBridgeProvider.overrideWith((ref) => AppLinkMobileBridge(ref)),
  updateOffersProvider.overrideWith(
    (ref) => isAndroidPlatform ? ref.watch(linkClientControllerProvider).updateOffers : null,
  ),
  updatePushesProvider.overrideWith(
    (ref) => isAndroidPlatform ? ref.watch(linkClientControllerProvider).updatePushes : null,
  ),
  updateSuggestionsProvider.overrideWith(
    (ref) => isDesktopPlatform ? ref.watch(linkHostControllerProvider).updateSuggestions : null,
  ),
  currentUpdatePeerProvider.overrideWith((ref) => ref.watch(linkHostControllerProvider).currentUpdatePeer),
  updatePushProvider.overrideWith((ref) => isDesktopPlatform ? ref.watch(linkHostControllerProvider).pushUpdate : null),
  updateRelayProvider.overrideWith((ref) {
    if (!isAndroidPlatform) return null;
    final link = ref.watch(linkClientControllerProvider);
    final binding = link.updateRelayBinding;
    void changed() {
      if (!identical(link.updateRelayBinding, binding)) ref.invalidateSelf();
    }

    link.addListener(changed);
    ref.onDispose(() => link.removeListener(changed));
    return binding == null ? null : () => link.openUpdateRelay(binding);
  }),
  updateRequestProvider.overrideWith((ref) {
    if (!isAndroidPlatform) return null;
    final link = ref.watch(linkClientControllerProvider);
    final binding = link.updateRelayBinding;
    void changed() {
      if (!identical(link.updateRelayBinding, binding)) ref.invalidateSelf();
    }

    link.addListener(changed);
    ref.onDispose(() => link.removeListener(changed));
    return binding == null ? null : link.requestDesktopUpdate;
  }),
  fileLocationsProvider.overrideWith(linkFileLocations),
  linkCredentialCatalogProvider.overrideWith(
    (ref) => () {
      final aiProfile = ref.read(aiConfigurationProvider).profile;
      return (
        hosts: [
          for (final h in ref.read(hostsProvider))
            if (!h.transient) (id: h.id.value, label: '${h.title} (${h.target})'),
        ],
        keys: [for (final k in ref.read(keysProvider)) (id: k.id, label: '${k.label} (${k.algorithm})')],
        aiProfileLabel: aiProfile == null ? null : 'Airy AI · ${aiProfile.model}',
      );
    },
  ),
  terminalSnippetsProvider.overrideWith(
    (ref) => [
      for (final snippet in ref.watch(snippetsProvider))
        if (!snippet.isKeys && !snippetHasTemplate(snippet.text)) CommandSnippet(snippet.text, snippet.label),
    ],
  ),
  keyReferencesProvider.overrideWith(
    (ref) =>
        (id) => ref.read(hostsProvider.notifier).library.keyReferences(id),
  ),
  snippetClipboardProvider.overrideWithValue(() async => (await Clipboard.getData(Clipboard.kTextPlain))?.text),
  snippetInsertionProvider.overrideWith(
    (ref) => (resolveText, {required run, cancel}) async {
      final session = ref.read(workspaceProvider.notifier).focusedSession;
      final confirm = ref.read(terminalInsertUiProvider).confirm;
      if (session == null || confirm == null) return InsertResult.unavailable;
      return session.insertResolved(
        resolveText,
        run: run,
        cancel: cancel,
        confirm: confirm,
        confirmMultiline: ref.read(settingsProvider).get(SettingKeys.confirmPaste),
      );
    },
  ),
  quickBarSequenceSenderProvider.overrideWith(
    (ref) =>
        (bytes) =>
            ref.read(workspaceProvider.notifier).focusedSession?.sendKeySequence(bytes) ?? InsertResult.unavailable,
  ),
  capabilityDispatcherProvider.overrideWith(
    (ref) => CapabilityDispatcher(audit: ref.read(auditLogProvider), [
      ...aiCapabilities(ref),
      ...hostCapabilities(ref),
      ...hostLibraryCapabilities(ref),
      ...keyCapabilities(ref),
      ...workspaceCapabilities(ref),
      ...settingsCapabilities(ref),
      ...fileCapabilities(ref),
      ...localFileCapabilities(ref),
      ...snippetCapabilities(ref),
      ...forwardCapabilities(ref),
    ]),
  ),
  paletteSourcesProvider.overrideWithValue([
    workspacePaletteEntries,
    hostPaletteEntries,
    filesPaletteEntries,
    settingsPaletteEntries,
    snippetPaletteEntries,
    forwardPaletteEntries,
  ]),
];
