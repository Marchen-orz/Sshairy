import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/form_field.dart';
import '../../../design/form_save.dart';
import '../../../design/privacy.dart';
import '../../../design/select.dart';
import '../../../design/theme.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/secret.dart';
import '../../../l10n/app_localizations.dart';
import '../../credentials/api.dart';
import '../../settings/api.dart';
import '../application/configuration.dart';
import '../application/model_credentials.dart';
import '../application/model_selection.dart';
import '../application/providers.dart';
import '../domain/model_profile.dart';
import 'model_picker.dart';

class AiSettings extends ConsumerStatefulWidget {
  const AiSettings({super.key});

  @override
  ConsumerState<AiSettings> createState() => _AiSettingsState();
}

class _AiSettingsState extends ConsumerState<AiSettings> {
  final _endpoint = TextEditingController(), _model = TextEditingController(), _key = TextEditingController();
  final _contextWindow = TextEditingController(), _maxOutput = TextEditingController();
  final _rules = TextEditingController();
  final _form = GlobalKey<FormState>();
  late AiConfiguration _initial;
  late bool _enabled, _inlineEnabled, _completionEnabled, _predictionEnabled;
  String _inlineModel = '', _completionModel = '', _reviewModel = '';
  var _customContext = false, _inlineAdvanced = false, _completionAdvanced = false;
  String? _providerIdentity;
  final _inlineExcludedHosts = <HostId>{}, _completionExcludedHosts = <HostId>{};
  late ModelProtocol _protocol;
  late ReasoningEffort _reasoningEffort;
  Timer? _checkTimer, _autoSaveTimer;
  var _generation = 0;
  var _confirmingDiscard = false,
      _working = false,
      _autoSavePending = false,
      _checking = false,
      _hasKey = false,
      _keyError = false,
      _removeKey = false,
      _conflict = false;
  String? _identity, _error;
  bool _savingApprovals = false, _approvalsSaveFailed = false;

  Future<void> _setSkipApprovals(bool value) async {
    if (_savingApprovals) return;
    final l = AppLocalizations.of(context);
    if (value) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          content: SingleChildScrollView(child: Text(l.aiSkipApprovalsWarning)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.aiSkipApprovalsEnable)),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }
    setState(() {
      _savingApprovals = true;
      _approvalsSaveFailed = false;
    });
    try {
      await ref.read(settingsProvider.notifier).set(SettingKeys.aiSkipApprovals, value);
    } on Object {
      _approvalsSaveFailed = true;
    } finally {
      if (mounted) setState(() => _savingApprovals = false);
    }
  }

  FormSaveController? _saveController;
  late final _saveEntry = FormSaveEntry(
    dirty: () => _dirty,
    canSave: () => !_working && !_initial.loadFailed && !_credentialBlocked && !_conflict,
    save: () async {
      _autoSaveTimer?.cancel();
      await _save();
      return mounted && !_dirty && _error == null && !_conflict;
    },
    reset: _reset,
    context: () => mounted ? context : null,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = FormSaveScope.maybeOf(context);
    if (identical(controller, _saveController)) return;
    _saveController?.unregister(_saveEntry);
    _saveController = controller;
    controller?.register(_saveEntry);
  }

  AiCredentials get _credentials => ref.read(aiCredentialsProvider);

  ModelProfile? get _profile {
    try {
      return ModelProfile(
        protocol: _protocol,
        endpoint: _endpoint.text.trim(),
        model: _model.text.trim(),
        tools: true,
        contextWindow: int.tryParse(_contextWindow.text) ?? 0,
        maxOutputTokens: int.tryParse(_maxOutput.text) ?? 0,
        reasoningEffort: _reasoningEffort,
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  String? get _draftIdentity {
    try {
      return ModelProfile(protocol: _protocol, endpoint: _endpoint.text.trim(), model: _model.text.trim()).identity;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  String? get _draftProvider {
    try {
      return jsonEncode([_protocol.name, ModelProfile.normalizeEndpoint(_endpoint.text.trim())]);
    } on FormatException {
      return null;
    }
  }

  String? get _catalogCredential => _removeKey ? null : _identity;

  void _selectModel(String value, {bool inline = false, bool completion = false, bool review = false}) {
    setState(() {
      if (inline) {
        _inlineModel = value;
      } else if (completion) {
        _completionModel = value;
      } else if (review) {
        _reviewModel = value;
      } else {
        _model.text = value;
        if (_inlineModel.isEmpty) _inlineModel = value;
        if (_completionModel.isEmpty) _completionModel = value;
        _identity ??= _draftIdentity;
      }
      _error = null;
    });
    _scheduleAutoSave(immediate: true);
  }

  bool get _emptyProfile => _endpoint.text.trim().isEmpty && _model.text.trim().isEmpty;
  // The key is optional: a pending or failed presence check must not block unrelated AI settings.
  bool get _credentialBlocked => (_checking || _keyError) && (_key.text.isNotEmpty || _removeKey);
  bool get _dirty =>
      _enabled != _initial.enabled ||
      _inlineEnabled != _initial.inlineEnabled ||
      _completionEnabled != _initial.completionEnabled ||
      _predictionEnabled != _initial.predictionEnabled ||
      !setEquals(_inlineExcludedHosts, _initial.inlineExcludedHosts) ||
      !setEquals(_completionExcludedHosts, _initial.completionExcludedHosts) ||
      _inlineModel != (_initial.inlineModel ?? _initial.profile?.model ?? '') ||
      _completionModel != (_initial.completionModel ?? _initial.profile?.model ?? '') ||
      _reviewModel != (_initial.reviewModel ?? '') ||
      _rules.text.trim() != (_initial.rules ?? '') ||
      jsonEncode(_profile?.toJson()) != jsonEncode(_initial.profile?.toJson()) ||
      _key.text.isNotEmpty ||
      _removeKey ||
      (!_emptyProfile && _profile == null);

  @override
  void initState() {
    super.initState();
    _load(ref.read(aiConfigurationProvider));
    _checkKey();
  }

  void _load(AiConfiguration config) {
    _checkTimer?.cancel();
    _generation++;
    _initial = config;
    _enabled = config.enabled;
    _inlineEnabled = config.inlineEnabled;
    _completionEnabled = config.completionEnabled;
    _predictionEnabled = config.predictionEnabled;
    _inlineExcludedHosts
      ..clear()
      ..addAll(config.inlineExcludedHosts);
    _completionExcludedHosts
      ..clear()
      ..addAll(config.completionExcludedHosts);
    _protocol = config.profile?.protocol ?? ModelProtocol.openai;
    _reasoningEffort = config.profile?.reasoningEffort ?? ReasoningEffort.modelDefault;
    _endpoint.text = config.profile?.endpoint ?? '';
    _model.text = config.profile?.model ?? '';
    _inlineModel = config.inlineModel ?? config.profile?.model ?? '';
    _completionModel = config.completionModel ?? config.profile?.model ?? '';
    _reviewModel = config.reviewModel ?? '';
    _rules.text = config.rules ?? '';
    _contextWindow.text = '${config.profile?.contextWindow ?? 1000000}';
    _customContext = !{1000000, 256000}.contains(int.tryParse(_contextWindow.text));
    _maxOutput.text = '${config.profile?.maxOutputTokens ?? 4096}';
    _key.clear();
    _identity = _draftIdentity;
    _providerIdentity = _draftProvider;
    _checking = _identity != null;
    _hasKey = _keyError = _removeKey = _conflict = false;
    _error = null;
  }

  @override
  void dispose() {
    _saveController?.unregister(_saveEntry);
    _checkTimer?.cancel();
    _autoSaveTimer?.cancel();
    _generation++;
    for (final controller in [_endpoint, _model, _key, _contextWindow, _maxOutput, _rules]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _scheduleAutoSave({bool immediate = false}) {
    _autoSaveTimer?.cancel();
    if (!mounted || _initial.loadFailed || _conflict) return;
    if (_working) {
      _autoSavePending = true;
      return;
    }
    if (immediate) {
      unawaited(_save());
      return;
    }
    _autoSaveTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) unawaited(_save());
    });
  }

  void _changed({bool identity = false, bool immediate = false}) {
    final nextProvider = _draftProvider;
    if (identity && nextProvider != _providerIdentity) {
      _checkTimer?.cancel();
      _generation++;
      _providerIdentity = nextProvider;
      _identity = _draftIdentity;
      _hasKey = _keyError = _removeKey = false;
      _checking = _identity != null;
      if (_identity != null) {
        _checkTimer = Timer(const Duration(milliseconds: 250), _checkKey);
      }
    }
    setState(() => _error = null);
    _scheduleAutoSave(immediate: immediate);
  }

  Future<void> _checkKey() async {
    final identity = _identity;
    final generation = ++_generation;
    if (identity == null || _initial.loadFailed) {
      if (mounted) setState(() => _checking = false);
      return;
    }
    setState(() {
      _checking = true;
      _keyError = false;
    });
    try {
      final exists = await _credentials.has(identity);
      if (!mounted || generation != _generation) return;
      setState(() {
        _hasKey = exists;
        _checking = false;
      });
      if (_dirty) _scheduleAutoSave(immediate: true);
    } on Object {
      if (!mounted || generation != _generation) return;
      setState(() {
        _checking = false;
        _keyError = true;
      });
    }
  }

  void _reset() {
    setState(() => _load(ref.read(aiConfigurationProvider)));
    _form.currentState?.reset();
    _checkKey();
  }

  void _configurationChanged(AiConfiguration? before, AiConfiguration next) {
    if (_working || (next.revision == _initial.revision && next.loadFailed == _initial.loadFailed)) {
      return;
    }
    if (_dirty) {
      setState(() => _conflict = true);
    } else {
      setState(() => _load(next));
      _checkKey();
    }
  }

  Future<void> _confirmDiscard() async {
    if (_confirmingDiscard || (_saveController?.busy ?? false)) return;
    _confirmingDiscard = true;
    final l = AppLocalizations.of(context);
    try {
      final discard = await showAppDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          title: Text(l.aiConfigTitle),
          content: Text(l.editDiscardInput),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.keepEditing)),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.discard)),
          ],
        ),
      );
      if (discard == true && mounted && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
    } finally {
      _confirmingDiscard = false;
    }
  }

  Future<void> _save() async {
    if (_working || _credentialBlocked || _conflict || _initial.loadFailed || !_dirty) {
      return;
    }
    final profile = _profile;
    if (profile == null && (_enabled || !_emptyProfile)) return;
    final l = AppLocalizations.of(context);
    final enabled = _enabled, remove = _removeKey, key = _key.text, identity = profile?.identity;
    final inlineEnabled = _inlineEnabled;
    final completionEnabled = _completionEnabled;
    final predictionEnabled = _predictionEnabled;
    final inlineExcluded = {..._inlineExcludedHosts};
    final completionExcluded = {..._completionExcludedHosts};
    final inlineModel = _inlineModel.isEmpty ? profile?.model : _inlineModel;
    final completionModel = _completionModel.isEmpty ? profile?.model : _completionModel;
    final reviewModel = _reviewModel.isEmpty ? null : _reviewModel;
    final rules = _rules.text.trim();
    final revision = _initial.revision;
    final notifier = ref.read(aiConfigurationProvider.notifier);
    var credentialChanged = false;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      if (ref.read(aiConfigurationProvider).revision != revision) {
        setState(() => _conflict = true);
        return;
      }
      if (identity != null && (remove || key.isNotEmpty)) {
        credentialChanged = true;
        if (remove) {
          await _credentials.clear(identity);
          if (_identity != null && _identity != identity) {
            await _credentials.clear(_identity!);
          }
        } else {
          await _credentials.save(identity, Secret(key));
        }
        _identity = identity;
        if (mounted) {
          if (_key.text == key) _key.clear();
          _hasKey = !remove;
          if (_removeKey == remove) _removeKey = false;
        }
      }
      if (profile != null &&
          !remove &&
          key.isEmpty &&
          _hasKey &&
          _identity != null &&
          _identity != identity &&
          _providerIdentity == _draftProvider) {
        await preserveModelKey(_credentials, _identity!, profile);
        credentialChanged = true;
        _identity = identity;
      }
      await notifier.save(
        enabled: enabled,
        profile: profile,
        expectedRevision: revision,
        inlineEnabled: inlineEnabled,
        completionEnabled: completionEnabled,
        predictionEnabled: predictionEnabled,
        inlineExcludedHosts: inlineExcluded,
        completionExcludedHosts: completionExcluded,
        inlineModel: inlineModel,
        completionModel: completionModel,
        reviewModel: reviewModel,
        rules: () => rules.isEmpty ? null : rules,
      );
      if (!mounted) return;
      final saved = ref.read(aiConfigurationProvider);
      setState(() {
        _initial = saved;
        _identity = identity ?? _draftIdentity;
        _providerIdentity = _draftProvider;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _error = credentialChanged ? l.aiConfigPartialSave : l.aiConfigSaveFailed;
        _conflict = ref.read(aiConfigurationProvider).revision != revision;
      });
    } finally {
      if (mounted) {
        final rerun = _autoSavePending;
        _autoSavePending = false;
        setState(() => _working = false);
        if (rerun && _dirty && _error == null && !_conflict) {
          _scheduleAutoSave();
        }
      }
    }
  }

  Widget _hostFilter({
    required String feature,
    required bool expanded,
    required Set<HostId> excluded,
    required bool blocked,
    required ValueChanged<bool> onExpanded,
  }) {
    final l = AppLocalizations.of(context);
    final hosts = ref.watch(aiTerminalHostsProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Semantics(
            expanded: expanded,
            child: TextButton.icon(
              key: ValueKey('ai-config-$feature-advanced'),
              onPressed: () => onExpanded(!expanded),
              icon: Icon(expanded ? AppIcons.expand_less_rounded : AppIcons.chevron_right_rounded, size: 18),
              label: Text(l.aiConfigFeatureAdvanced),
            ),
          ),
        ),
        if (expanded) ...[
          Text(l.aiConfigAvailableHosts, style: Theme.of(context).textTheme.bodySmall),
          for (final host in hosts)
            AppToggleRow(
              key: ValueKey('ai-config-$feature-host-${host.id.value}'),
              title: PrivacyScope.mask(context, host.label),
              value: !excluded.contains(host.id),
              checkbox: true,
              onChanged: blocked
                  ? null
                  : (selected) {
                      setState(() {
                        if (selected) {
                          excluded.remove(host.id);
                        } else {
                          excluded.add(host.id);
                        }
                      });
                      _scheduleAutoSave(immediate: true);
                    },
            ),
          if (hosts.isEmpty) Text(l.aiConfigFeatureNoHosts, style: Theme.of(context).textTheme.bodySmall),
        ],
      ],
    );
  }

  /// Device settings, not part of ai.json: when Airy pauses for a go-ahead and how many tools one reply may run.
  Widget _agentLimits(bool locked) {
    final l = AppLocalizations.of(context);
    final settings = ref.watch(settingsProvider);
    final writer = ref.read(settingsProvider.notifier);
    final pause = settings.get(SettingKeys.aiAgentPauseSteps), batch = settings.get(SettingKeys.aiAgentToolBatch);
    return Row(
      children: [
        Expanded(
          child: AppSelect<int>(
            key: const ValueKey('ai-config-pause-steps'),
            label: l.aiAgentPauseSteps,
            value: pause,
            options: [
              for (final n in ({0, 20, 50, 100, 200, pause}.toList()..sort()))
                AppOption(n, n == 0 ? l.aiAgentPauseOff : '$n'),
            ],
            onChanged: locked ? null : (v) => writer.set(SettingKeys.aiAgentPauseSteps, v),
          ),
        ),
        const SizedBox(width: Space.md),
        Expanded(
          child: AppSelect<int>(
            key: const ValueKey('ai-config-tool-batch'),
            label: l.aiAgentToolBatch,
            value: batch,
            options: [
              for (final n in ({8, 16, 25, 50, 100, batch}.toList()..sort())) AppOption(n, '$n'),
            ],
            onChanged: locked ? null : (v) => writer.set(SettingKeys.aiAgentToolBatch, v),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(aiConfigurationProvider, _configurationChanged);
    final config = ref.watch(aiConfigurationProvider);
    final effective = ref.watch(effectiveAgentProfileProvider);
    final reviewDefault =
        effective != null && _draftProvider == jsonEncode([effective.protocol.name, effective.endpoint])
        ? effective.model
        : _model.text;
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    _saveController?.changed();
    final blocked = config.loadFailed;
    final locked = blocked || !_enabled;
    final incomplete = (_enabled || !_emptyProfile) && _profile == null && _dirty;
    final contextTokens = int.tryParse(_contextWindow.text) ?? 0;
    final outputTokens = int.tryParse(_maxOutput.text) ?? 0;
    final validContext = ModelProfile.validContextWindow(contextTokens);
    final outputError = switch (outputTokens) {
      _ when !incomplete => null,
      _ when !ModelProfile.validMaxOutput(outputTokens) => l.aiConfigOutputInvalid,
      _ when validContext && outputTokens >= contextTokens => l.aiConfigOutputTooLarge,
      _ => null,
    };
    final errorStyle = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error);
    // ignore: deprecated_member_use, provider.exist is not in riverpod 3.5.0 yet
    final activeRuntime = ref.exists(agentRuntimeProvider) ? ref.watch(agentRuntimeProvider) : null;
    const gap = SizedBox(height: Space.md);
    return Focus(
      canRequestFocus: false,
      onFocusChange: (hasFocus) {
        if (!hasFocus && _dirty) _scheduleAutoSave(immediate: true);
      },
      child: Form(
        key: _form,
        canPop: !incomplete,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && incomplete) unawaited(_confirmDiscard());
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (config.loadFailed) ...[
              Text(l.aiConfigLoadFailed, style: TextStyle(color: theme.colorScheme.error)),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _working
                      ? null
                      : () {
                          ref.read(aiConfigurationProvider.notifier).reload();
                          _reset();
                        },
                  child: Text(l.retryAction),
                ),
              ),
              gap,
            ],
            AppToggleRow(
              title: l.aiConfigEnabled,
              value: _enabled,
              onChanged: blocked
                  ? null
                  : (v) {
                      setState(() => _enabled = v);
                      _scheduleAutoSave(immediate: true);
                    },
            ),
            gap,
            if (incomplete) ...[Text(l.aiConfigInvalid, style: errorStyle), gap],
            AppSelect<ModelProtocol>(
              value: _protocol,
              options: [
                AppOption(ModelProtocol.anthropic, l.aiConfigAnthropic),
                AppOption(ModelProtocol.openai, l.aiConfigOpenAi),
                AppOption(ModelProtocol.responses, l.aiConfigResponses),
              ],
              onChanged: locked
                  ? null
                  : (v) {
                      _protocol = v;
                      _changed(identity: true, immediate: true);
                    },
            ),
            gap,
            AppFormField(
              label: l.aiConfigEndpoint,
              helperText: l.aiConfigEndpointHint,
              child: PrivacyTextFormField(
                key: const ValueKey('ai-config-endpoint'),
                controller: _endpoint,
                onlyWhenSensitive: true,
                enabled: !locked,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: AppFormField.decoration(context).copyWith(
                  errorText: incomplete && _draftProvider == null ? l.aiConfigEndpointInvalid : null,
                  errorMaxLines: 2,
                ),
                onChanged: (_) => _changed(identity: true),
                onFieldSubmitted: (_) => _scheduleAutoSave(immediate: true),
              ),
            ),
            gap,
            AppFormField(
              label: l.aiConfigApiKeyOptional,
              child: TextField(
                key: const ValueKey('ai-config-key'),
                controller: _key,
                enabled: !locked && !_checking && !_keyError && _draftProvider != null,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: AppFormField.decoration(context),
                onChanged: (_) {
                  setState(() {
                    _removeKey = false;
                    _error = null;
                  });
                  _scheduleAutoSave();
                },
                onSubmitted: (_) => _scheduleAutoSave(immediate: true),
              ),
            ),
            const SizedBox(height: Space.xs),
            Text(
              _checking
                  ? l.aiConfigKeyLoading
                  : _keyError
                  ? l.aiConfigKeyLoadFailed
                  : _removeKey
                  ? l.aiConfigKeyRemoved
                  : _hasKey
                  ? l.aiConfigKeySaved
                  : l.aiConfigKeyMissing,
              style: theme.textTheme.bodySmall?.copyWith(color: _keyError ? theme.colorScheme.error : null),
            ),
            if (_keyError)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(onPressed: locked ? null : _checkKey, child: Text(l.retryAction)),
              ),
            if (_hasKey && !_removeKey)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: locked
                      ? null
                      : () {
                          setState(() {
                            _removeKey = true;
                            _key.clear();
                            _error = null;
                          });
                          _scheduleAutoSave(immediate: true);
                        },
                  child: Text(l.aiConfigRemoveKey),
                ),
              ),
            gap,
            AiModelPicker(
              key: const ValueKey('ai-config-model'),
              value: _model.text,
              label: l.aiConfigAgentModel,
              protocol: _protocol,
              endpoint: _endpoint.text.trim(),
              credentialIdentity: _catalogCredential,
              draftKey: _key.text.isEmpty ? null : Secret(_key.text),
              onChanged: locked || _draftProvider == null ? null : _selectModel,
            ),
            if (incomplete && _draftProvider != null && !ModelProfile.validModelId(_model.text.trim())) ...[
              const SizedBox(height: Space.xs),
              Text(l.aiConfigModelRequired, style: errorStyle),
            ],
            gap,
            AiModelPicker(
              key: const ValueKey('ai-config-review-model'),
              value: _reviewModel.isEmpty ? reviewDefault : _reviewModel,
              label: l.aiConfigReviewModel,
              protocol: _protocol,
              endpoint: _endpoint.text.trim(),
              credentialIdentity: _catalogCredential,
              draftKey: _key.text.isEmpty ? null : Secret(_key.text),
              onChanged: locked || _draftProvider == null ? null : (value) => _selectModel(value, review: true),
            ),
            gap,
            AppFormField(
              label: l.aiReasoningEffort,
              child: ListenableBuilder(
                listenable: Listenable.merge([activeRuntime]),
                builder: (context, _) => AppSelect<ReasoningEffort>(
                  key: const ValueKey('ai-config-reasoning'),
                  value: _reasoningEffort,
                  options: [
                    AppOption(ReasoningEffort.modelDefault, l.aiReasoningDefault),
                    AppOption(ReasoningEffort.off, l.aiReasoningOff),
                    AppOption(ReasoningEffort.low, l.aiReasoningLow),
                    AppOption(ReasoningEffort.medium, l.aiReasoningMedium),
                    AppOption(ReasoningEffort.high, l.aiReasoningHigh),
                  ],
                  onChanged: locked || (activeRuntime?.busy ?? false)
                      ? null
                      : (value) {
                          setState(() => _reasoningEffort = value);
                          _scheduleAutoSave(immediate: true);
                        },
                ),
              ),
            ),
            gap,
            Text(l.aiConfigAdvanced, style: theme.textTheme.titleSmall),
            const SizedBox(height: Space.sm),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = ((constraints.maxWidth + Space.md) / (210 + Space.md)).floor().clamp(
                  1,
                  _customContext ? 3 : 2,
                );
                final width = (constraints.maxWidth - Space.md * (columns - 1)) / columns;
                return Wrap(
                  spacing: Space.md,
                  runSpacing: Space.md,
                  children: [
                    SizedBox(
                      width: width,
                      child: AppFormField(
                        label: l.aiConfigContextWindow,
                        child: AppSelect<int>(
                          key: const ValueKey('ai-config-context-preset'),
                          value: _customContext ? -1 : int.parse(_contextWindow.text),
                          options: [
                            const AppOption(1000000, '1M'),
                            const AppOption(256000, '256K'),
                            AppOption(-1, l.aiConfigContextCustom),
                          ],
                          onChanged: locked
                              ? null
                              : (value) {
                                  setState(() {
                                    _customContext = value == -1;
                                    if (!_customContext) {
                                      _contextWindow.text = '$value';
                                    }
                                    _error = null;
                                  });
                                  if (!_customContext) _scheduleAutoSave(immediate: true);
                                },
                        ),
                      ),
                    ),
                    if (_customContext)
                      SizedBox(
                        width: width,
                        child: AppFormField(
                          label: l.aiConfigContextWindow,
                          child: TextFormField(
                            key: const ValueKey('ai-config-context-custom'),
                            controller: _contextWindow,
                            enabled: !locked,
                            keyboardType: TextInputType.number,
                            decoration: AppFormField.decoration(context).copyWith(
                              errorText: incomplete && !validContext ? l.aiConfigContextInvalid : null,
                              errorMaxLines: 3,
                            ),
                            onChanged: (_) => _changed(),
                            onFieldSubmitted: (_) => _scheduleAutoSave(immediate: true),
                          ),
                        ),
                      ),
                    SizedBox(
                      width: width,
                      child: AppFormField(
                        label: l.aiConfigMaxOutput,
                        child: TextFormField(
                          key: const ValueKey('ai-config-max-output'),
                          controller: _maxOutput,
                          enabled: !locked,
                          keyboardType: TextInputType.number,
                          decoration: AppFormField.decoration(context).copyWith(errorText: outputError, errorMaxLines: 3),
                          onChanged: (_) => _changed(),
                          onFieldSubmitted: (_) => _scheduleAutoSave(immediate: true),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
            gap,
            AppToggleRow(
              key: const ValueKey('ai-config-stream-output'),
              title: l.aiStreamOutput,
              value: ref.watch(settingsProvider).get(SettingKeys.aiStreamOutput),
              onChanged: locked ? null : (v) => ref.read(settingsProvider.notifier).set(SettingKeys.aiStreamOutput, v),
            ),
            const SizedBox(height: Space.xs),
            Text(
              l.aiStreamOutputHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            gap,
            AppToggleRow(
              key: const ValueKey('ai-config-skip-approvals'),
              title: l.aiSkipApprovals,
              value: ref.watch(settingsProvider).get(SettingKeys.aiSkipApprovals),
              onChanged: _savingApprovals ? null : _setSkipApprovals,
            ),
            if (_approvalsSaveFailed) Text(l.errSave, style: TextStyle(color: theme.colorScheme.error)),
            gap,
            AppToggleRow(
              key: const ValueKey('ai-config-secret-filter'),
              title: l.aiSecretFilter,
              value: ref.watch(settingsProvider).get(SettingKeys.aiSecretFilter),
              onChanged: blocked ? null : (v) => ref.read(settingsProvider.notifier).set(SettingKeys.aiSecretFilter, v),
            ),
            const SizedBox(height: Space.xs),
            Text(
              l.aiSecretFilterHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            gap,
            const Divider(),
            gap,
            AppToggleRow(
              key: const ValueKey('ai-config-inline'),
              title: l.aiConfigInline,
              value: _inlineEnabled,
              onChanged: locked || _profile == null
                  ? null
                  : (v) {
                      setState(() => _inlineEnabled = v);
                      _scheduleAutoSave(immediate: true);
                    },
            ),
            const SizedBox(height: Space.xs),
            Text(
              l.aiConfigInlineHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            gap,
            AiModelPicker(
              key: const ValueKey('ai-config-inline-model'),
              value: _inlineModel,
              label: l.aiConfigInlineModel,
              protocol: _protocol,
              endpoint: _endpoint.text.trim(),
              credentialIdentity: _catalogCredential,
              draftKey: _key.text.isEmpty ? null : Secret(_key.text),
              onChanged: locked || _draftProvider == null ? null : (value) => _selectModel(value, inline: true),
            ),
            if (_inlineEnabled) ...[
              AppToggleRow(
                title: l.aiInlineCompatibility,
                value: ref.watch(settingsProvider).get(SettingKeys.aiInlineCompatibility),
                onChanged: locked
                    ? null
                    : (v) => ref.read(settingsProvider.notifier).set(SettingKeys.aiInlineCompatibility, v),
              ),
              const SizedBox(height: Space.xs),
              _hostFilter(
                feature: 'inline',
                expanded: _inlineAdvanced,
                excluded: _inlineExcludedHosts,
                blocked: locked,
                onExpanded: (value) => setState(() => _inlineAdvanced = value),
              ),
            ],
            gap,
            AppToggleRow(
              key: const ValueKey('ai-config-completion'),
              title: l.aiConfigCompletion,
              value: _completionEnabled,
              onChanged: locked || _profile == null
                  ? null
                  : (v) {
                      setState(() => _completionEnabled = v);
                      _scheduleAutoSave(immediate: true);
                    },
            ),
            const SizedBox(height: Space.xs),
            Text(
              l.aiConfigCompletionHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            ValueListenableBuilder(
              valueListenable: ref.watch(aiTerminalServiceProvider).completionStats,
              builder: (context, stats, _) => stats.requests == 0
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: Space.xs),
                      child: Text(
                        key: const ValueKey('ai-config-completion-stats'),
                        l.aiCompletionStats(
                          stats.requests,
                          stats.suggested,
                          stats.abstained,
                          stats.rejected,
                          stats.accepted,
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
            ),
            const SizedBox(height: Space.sm),
            AiModelPicker(
              key: const ValueKey('ai-config-completion-model'),
              value: _completionModel,
              label: l.aiConfigCompletionModel,
              protocol: _protocol,
              endpoint: _endpoint.text.trim(),
              credentialIdentity: _catalogCredential,
              draftKey: _key.text.isEmpty ? null : Secret(_key.text),
              onChanged: locked || _draftProvider == null ? null : (value) => _selectModel(value, completion: true),
            ),
            if (_completionEnabled) ...[
              const SizedBox(height: Space.xs),
              AppToggleRow(
                key: const ValueKey('ai-config-prediction'),
                title: l.aiConfigPrediction,
                value: _predictionEnabled,
                onChanged: locked
                    ? null
                    : (v) {
                        setState(() => _predictionEnabled = v);
                        _scheduleAutoSave(immediate: true);
                      },
              ),
              const SizedBox(height: Space.xs),
              Text(
                l.aiConfigPredictionHint,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: Space.xs),
              _hostFilter(
                feature: 'completion',
                expanded: _completionAdvanced,
                excluded: _completionExcludedHosts,
                blocked: locked,
                onExpanded: (value) => setState(() => _completionAdvanced = value),
              ),
            ],
            gap,
            AppFormField(
              label: l.aiRules,
              child: TextFormField(
                key: const ValueKey('ai-config-rules'),
                controller: _rules,
                enabled: !locked,
                minLines: 2,
                maxLines: 6,
                maxLength: AiConfiguration.rulesLimit,
                decoration: AppFormField.decoration(context).copyWith(
                  hintText: l.aiRulesHint,
                  counterText: '',
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: Space.sm),
                ),
                onChanged: (_) => _scheduleAutoSave(),
              ),
            ),
            gap,
            _agentLimits(locked),
            if (_error != null || _conflict) ...[
              const SizedBox(height: Space.sm),
              Text(_error ?? l.aiConfigConflict, style: TextStyle(color: theme.colorScheme.error)),
            ],
          ],
        ),
      ),
    );
  }
}
