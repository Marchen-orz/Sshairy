import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../settings/api.dart';
import '../domain/model_profile.dart';
import 'configuration.dart';

/// The panel remembers the last model for the same protocol and endpoint; other destinations use their default.
final selectedAgentModelProvider = NotifierProvider<SelectedAgentModel, String?>(SelectedAgentModel.new);

class SelectedAgentModel extends Notifier<String?> {
  /// Keeps the pick while the saved write is in flight, so a configuration revision cannot revert it.
  String? _chosen;
  String? _chosenDestination;

  ModelProfile? _service;
  ModelProfile? get service => _service;

  // A supplier switch can keep exactly the same model ID.
  @override
  bool updateShouldNotify(String? previous, String? next) => true;

  @override
  String? build() {
    final config = ref.watch(aiConfigurationProvider);
    _service = config.profile;
    final directory = config.directory;
    if (directory == null) return null;
    final settings = ref.read(settingsProvider);
    final destination = _chosenDestination ?? settings.get(SettingKeys.agentModelEndpoint);
    final model = _chosen ?? settings.get(SettingKeys.agentModel);
    if (model == null || !ModelProfile.validModelId(model)) return null;
    final match = directory.items.where((s) => s.profile.destination == destination).firstOrNull;
    if (match == null) return null;
    _service = match.profile;
    return model;
  }

  void select(String model, {ModelProfile? service}) {
    final config = ref.read(aiConfigurationProvider);
    final profile = service ?? _service ?? config.profile;
    if (profile == null || !ModelProfile.validModelId(model)) return;
    final directory = config.directory;
    if (directory == null) return;
    final index = directory.indexOf(profile);
    if (index < 0) return;
    _service = directory.items[index].profile;
    _chosen = model;
    _chosenDestination = profile.destination;
    state = model;
    ref.read(settingsProvider.notifier).patch({
      SettingKeys.agentModel.key: model,
      SettingKeys.agentModelEndpoint.key: _chosenDestination!,
    }).ignore();
  }

  Future<void> forgetSupplier(String destination) async {
    final settings = ref.read(settingsProvider);
    final patch = <String, Object?>{};
    if ((_chosenDestination ?? settings.get(SettingKeys.agentModelEndpoint)) == destination) {
      _chosenDestination = _chosen = null;
      _service = ref.read(aiConfigurationProvider).profile;
      state = null;
      patch[SettingKeys.agentModel.key] = null;
      patch[SettingKeys.agentModelEndpoint.key] = null;
    }
    final favorites = settings.get(SettingKeys.aiFavoriteModels);
    if (favorites.containsKey(destination)) {
      patch[SettingKeys.aiFavoriteModels.key] = {...favorites}..remove(destination);
    }
    if (patch.isNotEmpty) await ref.read(settingsProvider.notifier).patch(patch);
  }

  static String destinationOf(ModelProfile profile) => profile.destination;
}

/// Separates the selection guard from the runtime's dependency on the selected profile.
final agentTurnActiveProvider = NotifierProvider<AgentTurnActive, bool>(AgentTurnActive.new);

class AgentTurnActive extends Notifier<bool> {
  @override
  bool build() => false;

  void update(bool active) {
    if (state != active) state = active;
  }
}

/// A conversation-local override; null follows the saved default.
final selectedAgentReasoningProvider = NotifierProvider<SelectedAgentReasoning, ReasoningEffort?>(
  SelectedAgentReasoning.new,
);

class SelectedAgentReasoning extends Notifier<ReasoningEffort?> {
  @override
  ReasoningEffort? build() {
    ref.watch(aiConfigurationProvider);
    return null;
  }

  void select(ReasoningEffort effort) {
    if (!ref.read(agentTurnActiveProvider)) state = effort;
  }

  void reset() {
    if (!ref.read(agentTurnActiveProvider)) state = null;
  }
}

final effectiveAgentProfileProvider = Provider<ModelProfile?>((ref) {
  final selected = ref.watch(selectedAgentModelProvider);
  final profile = ref.read(selectedAgentModelProvider.notifier).service;
  final reasoning = ref.watch(selectedAgentReasoningProvider);
  return profile?.withModel(selected ?? profile.model, tools: true, reasoningEffort: reasoning);
});
