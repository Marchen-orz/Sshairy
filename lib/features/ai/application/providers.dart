import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/ids.dart';
import '../../capabilities/api.dart';
import '../../credentials/api.dart';
import '../../settings/api.dart';
import '../../terminal/api.dart';
import '../adapters/model_provider.dart';
import '../adapters/operation_journal.dart';
import '../domain/agent.dart';
import '../domain/model.dart';
import '../domain/resources.dart';
import 'configuration.dart';
import 'model_selection.dart';
import 'runtime.dart';
import 'terminal_service.dart';

/// The UI language for model-generated user-visible text, including command summaries.
final aiResponseLanguageProvider = Provider<String Function()>((ref) {
  return () {
    final selected = ref.read(settingsProvider).locale;
    if (selected != null) return selected == 'zh' ? 'zh' : 'en';
    for (final locale in PlatformDispatcher.instance.locales) {
      if (locale.languageCode == 'zh') return 'zh';
      if (locale.languageCode == 'en') return 'en';
    }
    return 'en';
  };
});

final aiTerminalServiceProvider = Provider<AiTerminalService>((ref) {
  final service = AiTerminalService(
    compatibility: () => ref.read(settingsProvider).get(SettingKeys.aiInlineCompatibility),
    model: ref.read(aiModelProvider),
    configuration: () => ref.read(aiConfigurationProvider),
    hosts: () => ref.read(aiTerminalHostsProvider),
    language: ref.read(aiResponseLanguageProvider),
    specOffers: CompletionSpecs.shared.offers,
    sensitivity: () => ref.read(settingsProvider).get(SettingKeys.aiCompletionSensitivity),
  );
  ref.listen(aiConfigurationProvider, (_, _) => service.invalidate());
  ref.listen(settingsProvider.select((s) => s.get(SettingKeys.aiInlineCompatibility)), (_, _) => service.invalidate());
  ref.listen(
    settingsProvider.select((s) => s.get(SettingKeys.aiCompletionSensitivity)),
    (_, _) => service.invalidate(),
  );
  ref.listen(aiTerminalHostsProvider, (_, _) => service.invalidate());
  final keys = ref.read(aiCredentialsProvider).changes.listen((_) => service.invalidate());
  ref.onDispose(keys.cancel);
  ref.onDispose(service.dispose);
  return service;
});

/// The app supplies opaque route/security fingerprints without connecting or exposing configuration.
final agentConversationRoutesProvider = Provider<Map<HostId, String> Function()>(
  (_) =>
      () => const {},
);

final agentTerminalHistoryProvider = Provider<TerminalHistoryReader?>((_) => null);
final agentResourceReaderProvider = Provider<AgentResourceReader?>((_) => null);
final agentBackendProvider = Provider<AgentBackend>((_) => throw StateError('Agent backend not installed'));
final aiModelProvider = Provider<ModelProvider>((ref) {
  final provider = HttpModelProvider(
    readKey: (identity) {
      final requested = jsonDecode(identity);
      final services = ref.read(aiConfigurationProvider).directory?.items;
      if (requested is List && requested.length == 3 && requested[2] is String && services != null) {
        for (final service in services) {
          final profile = service.profile;
          if (profile.protocol.name == requested[0] && profile.endpoint == requested[1]) {
            return ref.read(aiCredentialsProvider).read(profile.identity);
          }
        }
      }
      return ref.read(aiCredentialsProvider).read(identity);
    },
  );
  ref.onDispose(provider.close);
  return provider;
});
final aiJournalProvider = Provider<OperationJournal>((ref) => JsonOperationJournal(ref.read(dataDirProvider)));
final agentRuntimeProvider = Provider<AgentRuntime>((ref) {
  final runtime = AgentRuntime(
    model: ref.read(aiModelProvider),
    estimateInputBytes: estimateModelRequestBytes,
    backend: ref.read(agentBackendProvider),
    terminalHistory: ref.read(agentTerminalHistoryProvider),
    resources: ref.read(agentResourceReaderProvider),
    journal: ref.read(aiJournalProvider),
    dispatcher: ref.read(capabilityDispatcherProvider),
    hostRoutes: () => ref.read(agentConversationRoutesProvider)(),
    reviewProfile: () => ref.read(aiConfigurationProvider).profileForReview ?? ref.read(effectiveAgentProfileProvider),
    language: ref.read(aiResponseLanguageProvider),
    rules: () => ref.read(aiConfigurationProvider).rules,
    pauseSteps: () => ref.read(settingsProvider).get(SettingKeys.aiAgentPauseSteps),
    toolBatch: () => ref.read(settingsProvider).get(SettingKeys.aiAgentToolBatch),
    streamOutput: () => ref.read(settingsProvider).get(SettingKeys.aiStreamOutput),
    configuration: () {
      final value = ref.read(aiConfigurationProvider);
      return (enabled: value.enabled, profile: ref.read(effectiveAgentProfileProvider), revision: value.revision);
    },
  );
  ref.listen(
    settingsProvider.select((s) => s.get(SettingKeys.aiSkipApprovals)),
    (_, enabled) => runtime.setSkipApprovals(enabled),
    fireImmediately: true,
  );
  final activeTurn = ref.read(agentTurnActiveProvider.notifier);
  void syncActivity() => activeTurn.update(runtime.busy);
  runtime.addListener(syncActivity);
  ref.onDispose(() => runtime.removeListener(syncActivity));
  ref.listen(aiConfigurationProvider, (_, _) => runtime.invalidateHostApprovals());
  ref.listen(effectiveAgentProfileProvider, (_, _) => runtime.invalidateHostApprovals());
  final keys = ref.read(aiCredentialsProvider).changes.listen((_) => runtime.invalidateHostApprovals());
  ref.onDispose(keys.cancel);
  ref.onDispose(runtime.dispose);
  return runtime;
});
