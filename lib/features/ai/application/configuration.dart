import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/json_file.dart';
import '../adapters/config_store.dart';
import '../domain/ai_providers.dart';
import '../domain/model_profile.dart';

class AiTerminalHost {
  const AiTerminalHost(this.id, this.label, this.signature, {this.notes, this.system});
  final HostId id;
  final String label, signature;

  /// The user's notes on this host and what the monitor read about its system; both untrusted text.
  final String? notes, system;
}

/// The app supplies effective nonsecret hosts; changes cancel affected terminal requests.
final aiTerminalHostsProvider = Provider<List<AiTerminalHost>>((_) => const []);

class AiConfiguration {
  const AiConfiguration({
    this.enabled = false,
    this.profile,
    this.providers,
    this.revision = 0,
    this.loadFailed = false,
    this.inlineEnabled = true,
    this.completionEnabled = true,
    this.predictionEnabled = false,
    this.inlineExcludedHosts = const {},
    this.completionExcludedHosts = const {},
    this.inlineModel,
    this.completionModel,
    this.reviewModel,
    this.rules,
  });

  /// The user's own instructions to every AI lane, sent as untrusted data (docs/AI.md §4.4).
  final String? rules;
  static const rulesLimit = 2048;

  final bool enabled, loadFailed;
  final ModelProfile? profile;
  final AiProviders? providers;
  AiProviders? get directory => providers ?? (profile == null ? null : AiProviders([AiSupplier(profile!)]));
  ModelProfile? _service(int? index) => index == null ? profile : providers!.items[index].profile;

  final int revision;
  final bool inlineEnabled, completionEnabled, predictionEnabled;
  final Set<HostId> inlineExcludedHosts, completionExcludedHosts;
  final String? inlineModel, completionModel, reviewModel;

  ModelProfile? get profileForReview => reviewModel == null
      ? null
      : _service(providers?.review)
            ?.withModel(reviewModel!, tools: false, reasoningEffort: ReasoningEffort.modelDefault);
  ModelProfile? get profileForInline =>
      _service(providers?.inline)
          ?.withModel(inlineModel ?? profile!.model, tools: false, reasoningEffort: ReasoningEffort.off);
  ModelProfile? get profileForCompletion =>
      _service(providers?.completion)
          ?.withModel(completionModel ?? profile!.model, tools: false, reasoningEffort: ReasoningEffort.off);
}

final aiConfigurationProvider = NotifierProvider<AiConfigurationController, AiConfiguration>(
  AiConfigurationController.new,
);

class AiConfigurationController extends Notifier<AiConfiguration> {
  late final _store = AiConfigStore('${ref.read(dataDirProvider)}/ai.json');
  JsonFileError? _loadError;
  Future<void> _pending = Future.value(), _lastSave = Future.value();

  @override
  AiConfiguration build() => _read();

  AiConfiguration _read({bool reload = false}) {
    try {
      final value = _store.read(reload: reload);
      _loadError = null;
      return AiConfiguration(
        enabled: value.enabled,
        profile: value.profile,
        providers: value.providers,
        revision: value.revision,
        inlineEnabled: value.inlineEnabled,
        completionEnabled: value.completionEnabled,
        predictionEnabled: value.predictionEnabled,
        inlineExcludedHosts: value.inlineExcludedHosts,
        completionExcludedHosts: value.completionExcludedHosts,
        inlineModel: value.inlineModel,
        completionModel: value.completionModel,
        reviewModel: value.reviewModel,
        rules: value.rules,
      );
    } on JsonFileError catch (error) {
      _loadError = error;
      return const AiConfiguration(loadFailed: true);
    }
  }

  void reload() => state = _read(reload: true);

  Future<void> get saved => _lastSave.then((_) => _store.saved);

  Future<void> removeSupplier(int index, {required int expectedRevision}) {
    final old = state.directory!;
    final next = old.without(index);
    final fallback = next?.profile.model;
    return save(
      expectedRevision: expectedRevision,
      enabled: next != null && state.enabled,
      providers: next,
      profile: next?.profile,
      inlineEnabled: next != null && state.inlineEnabled,
      completionEnabled: next != null && state.completionEnabled,
      predictionEnabled: next != null && state.predictionEnabled,
      inlineModel: old.inline == index ? fallback : state.inlineModel,
      completionModel: old.completion == index ? fallback : state.completionModel,
      reviewModel: state.reviewModel != null && old.review == index ? fallback : state.reviewModel,
    );
  }

  Future<void> save({
    required bool enabled,
    required ModelProfile? profile,
    int? expectedRevision,
    AiProviders? providers,
    bool? inlineEnabled,
    bool? completionEnabled,
    bool? predictionEnabled,
    Set<HostId>? inlineExcludedHosts,
    Set<HostId>? completionExcludedHosts,
    String? inlineModel,
    String? completionModel,
    String? reviewModel,
    String? Function()? rules,
  }) {
    final inlineExcluded = inlineExcludedHosts == null ? null : Set<HostId>.unmodifiable(inlineExcludedHosts);
    final completionExcluded = completionExcludedHosts == null
        ? null
        : Set<HostId>.unmodifiable(completionExcludedHosts);
    final next = _pending.then((_) async {
      if (_loadError case final error?) throw error;
      if (enabled && profile == null) throw ArgumentError('AI profile required');
      final checked = profile == null ? null : ModelProfile.fromJson(profile.toJson());
      if (providers != null && providers.profile.identity != checked?.identity) {
        throw ArgumentError('AI provider mismatch');
      }
      final sameProvider = checked?.protocol == state.profile?.protocol && checked?.endpoint == state.profile?.endpoint;
      final selectedInline = checked == null
          ? null
          : inlineModel ?? (sameProvider ? state.inlineModel : null) ?? checked.model;
      final selectedCompletion = checked == null
          ? null
          : completionModel ?? (sameProvider ? state.completionModel : null) ?? checked.model;
      final selectedReview = checked == null
          ? null
          : reviewModel ?? (providers == null && sameProvider ? state.reviewModel : null);
      await _store.write(
        enabled: enabled,
        profile: checked,
        providers: providers,
        expectedRevision: expectedRevision ?? state.revision,
        inlineEnabled: inlineEnabled ?? state.inlineEnabled,
        completionEnabled: completionEnabled ?? state.completionEnabled,
        predictionEnabled: predictionEnabled ?? state.predictionEnabled,
        inlineExcludedHosts: inlineExcluded ?? state.inlineExcludedHosts,
        completionExcludedHosts: completionExcluded ?? state.completionExcludedHosts,
        inlineModel: selectedInline,
        completionModel: selectedCompletion,
        reviewModel: selectedReview,
        rules: rules == null ? state.rules : rules(),
      );
      state = _read();
    });
    _lastSave = next;
    _pending = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Writes a WebDAV merge result as given, without the role-model carry-over [save] applies
  /// (docs/WEBDAV_SYNC.md §1). The API key is not part of it.
  Future<void> replaceSynced(AiConfiguration value) {
    final next = _pending.then((_) async {
      if (_loadError case final error?) throw error;
      if (value.enabled && value.profile == null) throw ArgumentError('AI profile required');
      await _store.write(
        enabled: value.enabled,
        profile: value.profile == null ? null : ModelProfile.fromJson(value.profile!.toJson()),
        expectedRevision: state.revision,
        providers: value.providers,
        inlineEnabled: value.inlineEnabled,
        completionEnabled: value.completionEnabled,
        predictionEnabled: value.predictionEnabled,
        inlineExcludedHosts: value.inlineExcludedHosts,
        completionExcludedHosts: value.completionExcludedHosts,
        inlineModel: value.inlineModel,
        completionModel: value.completionModel,
        reviewModel: value.reviewModel,
        rules: value.rules,
      );
      state = _read();
    });
    _lastSave = next;
    _pending = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }
}
