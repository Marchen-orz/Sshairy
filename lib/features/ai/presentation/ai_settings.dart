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
import '../domain/ai_providers.dart';
import '../domain/model_profile.dart';
import 'model_picker.dart';
import 'supplier_mark.dart';

enum _ModelRole { agent, inline, completion, review }

class AiSettings extends ConsumerStatefulWidget {
  const AiSettings({super.key}) : editorIndex = null;
  const AiSettings._editor(this.editorIndex);
  final int? editorIndex;

  @override
  ConsumerState<AiSettings> createState() => _AiSettingsState();
}

class _AiSettingsState extends ConsumerState<AiSettings> {
  final _endpoint = TextEditingController(), _model = TextEditingController(), _key = TextEditingController();
  final _contextWindow = TextEditingController(), _maxOutput = TextEditingController();
  final _rules = TextEditingController(), _name = TextEditingController();
  int _edit = 0, _agent = 0, _inline = 0, _completion = 0, _review = 0;
  bool get _adding => widget.editorIndex == _items.length;
  bool get _editor => widget.editorIndex != null;

  List<AiSupplier> get _items => _initial.directory?.items ?? const [];
  AiSupplier? get _edited => _edit < _items.length ? _items[_edit] : null;
  bool get _duplicate {
    final draft = _draftProvider;
    return draft != null && _items.indexed.any((e) => e.$1 != _edit && e.$2.profile.destination == draft);
  }

  AiProviders? _directory(ModelProfile? profile) {
    if (profile == null) return null;
    final items = [..._items];
    final supplier = AiSupplier(profile, _name.text.trim());
    if (_edit == items.length) {
      items.add(supplier);
    } else {
      items[_edit] = supplier;
    }
    return AiProviders(
      items,
      agent: _agent,
      inline: _inline,
      completion: _completion,
      review: _reviewModel.isEmpty ? _agent : _review,
    );
  }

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
    if (_editor) return;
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
      return '${_protocol.name} ${ModelProfile.normalizeEndpoint(_endpoint.text.trim())}';
    } on FormatException {
      return null;
    }
  }

  String? get _catalogCredential => _removeKey ? null : _identity;

  void _selectModel(_ModelRole role, int index, String value) {
    if (_conflict || _adding) return;
    if (role == _ModelRole.agent && _edit != index) {
      if (_dirty || _working) return;
      _editSupplier(index);
      _checkKey();
    }
    setState(() {
      switch (role) {
        case _ModelRole.inline:
          _inline = index;
          _inlineModel = value;
        case _ModelRole.completion:
          _completion = index;
          _completionModel = value;
        case _ModelRole.review:
          _review = index;
          _reviewModel = value;
        case _ModelRole.agent:
          _agent = index;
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
  bool get _credentialBlocked =>
      (_checking || _keyError) &&
      (_key.text.isNotEmpty ||
          _removeKey ||
          (_identity != null && _identity != _draftIdentity && _providerIdentity == _draftProvider));
  bool get _dirty =>
      _adding ||
      _name.text.trim() != (_edited?.name ?? '') ||
      _agent != (_initial.providers?.agent ?? 0) ||
      _inline != (_initial.providers?.inline ?? 0) ||
      _completion != (_initial.providers?.completion ?? 0) ||
      (_reviewModel.isNotEmpty && _review != (_initial.providers?.review ?? 0)) ||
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
      jsonEncode(_profile?.toJson()) != jsonEncode(_edited?.profile.toJson()) ||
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
    _agent = config.providers?.agent ?? 0;
    _inline = config.providers?.inline ?? 0;
    _completion = config.providers?.completion ?? 0;
    _review = config.providers?.review ?? 0;
    _inlineModel = config.inlineModel ?? config.profile?.model ?? '';
    _completionModel = config.completionModel ?? config.profile?.model ?? '';
    _reviewModel = config.reviewModel ?? '';
    _rules.text = config.rules ?? '';
    _conflict = false;
    _editSupplier(widget.editorIndex ?? _agent);
  }

  void _editSupplier(int index) {
    _checkTimer?.cancel();
    _autoSaveTimer?.cancel();
    _generation++;
    _edit = index;
    final profile = _edited?.profile;
    _name.text = _edited?.name ?? '';
    _protocol = profile?.protocol ?? ModelProtocol.openai;
    _reasoningEffort = profile?.reasoningEffort ?? ReasoningEffort.modelDefault;
    _endpoint.text = profile?.endpoint ?? '';
    _model.text = profile?.model ?? '';
    _contextWindow.text = '${profile?.contextWindow ?? 1000000}';
    _customContext = !{1000000, 256000}.contains(int.tryParse(_contextWindow.text));
    _maxOutput.text = '${profile?.maxOutputTokens ?? 4096}';
    _key.clear();
    _identity = _draftIdentity;
    _providerIdentity = _draftProvider;
    _checking = _identity != null;
    _hasKey = _keyError = _removeKey = false;
    _error = null;
  }

  Future<void> _openSupplier(int index) =>
      showAppDialog<void>(context: context, builder: (_) => AiSettings._editor(index));

  Future<void> _deleteSupplier(int index) async {
    final l = AppLocalizations.of(context);
    final old = _initial.directory!;
    final revision = _initial.revision;
    final next = old.without(index);
    final active = ref.read(effectiveAgentProfileProvider);
    final affected = {
      old.agent,
      old.inline,
      old.completion,
      if (_reviewModel.isNotEmpty) old.review,
      if (active != null) old.indexOf(active),
    }.contains(index);
    final message = [
      if (next == null)
        l.aiSupplierDisable
      else if (affected)
        l.aiSupplierRedirect('${next.label(next.agent)} · ${next.profile.model}'),
      l.aiSupplierDeleteKey,
    ].join(' ');
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        title: Text('${l.aiSupplierDelete} · ${old.label(index)}'),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.delete)),
        ],
      ),
    );
    if (!mounted || confirmed != true || _initial.revision != revision || _dirty || _working || _conflict) return;
    setState(() {
      _working = true;
      _error = null;
    });
    final credentials = _credentials;
    final selection = ref.read(selectedAgentModelProvider.notifier);
    final removed = old.items[index].profile;
    var deleted = false;
    try {
      await ref.read(aiConfigurationProvider.notifier).removeSupplier(index, expectedRevision: revision);
      deleted = true;
      if (mounted) setState(() => _load(ref.read(aiConfigurationProvider)));
      await Future.wait([credentials.clear(removed.identity), selection.forgetSupplier(removed.destination)]);
    } on Object {
      if (mounted) setState(() => _error = deleted ? l.aiSupplierCleanupFailed : l.aiConfigSaveFailed);
    } finally {
      if (mounted) {
        setState(() => _working = false);
        _checkKey();
      }
    }
  }

  @override
  void dispose() {
    _saveController?.unregister(_saveEntry);
    _checkTimer?.cancel();
    _autoSaveTimer?.cancel();
    _generation++;
    for (final controller in [_endpoint, _model, _key, _contextWindow, _maxOutput, _rules, _name]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _scheduleAutoSave({bool immediate = false}) {
    _autoSaveTimer?.cancel();
    if (!mounted || _initial.loadFailed || _conflict || _editor) return;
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
    _form.currentState?.reset();
    setState(() => _load(ref.read(aiConfigurationProvider)));
    _checkKey();
  }

  void _configurationChanged(AiConfiguration? before, AiConfiguration next) {
    if (_working || (next.revision == _initial.revision && next.loadFailed == _initial.loadFailed)) {
      return;
    }
    if (_editor || _dirty) {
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
    if (_duplicate ||
        !AiProviders.validName(_name.text.trim()) ||
        (profile == null && (_enabled || !_emptyProfile || _adding))) {
      return;
    }
    final directory = _directory(profile);
    final destination = _draftProvider;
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
        profile: directory?.profile,
        providers: directory,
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
      if (_editor) {
        Navigator.pop(context);
        return;
      }
      final saved = ref.read(aiConfigurationProvider);
      setState(() {
        _initial = saved;
        if (_draftProvider == destination) {
          _identity = identity ?? _draftIdentity;
          _providerIdentity = destination;
        }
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

  Widget _supplierList(AppLocalizations l, bool locked) {
    final directory = _initial.directory!;
    final editable = !locked && !_working && !_dirty;
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: Text(l.aiSupplier, style: Theme.of(context).textTheme.titleSmall)),
            TextButton.icon(
              key: const ValueKey('ai-supplier-add'),
              onPressed: editable && _items.length < AiProviders.limit ? () => _openSupplier(_items.length) : null,
              icon: Icon(AppIcons.add, size: 16),
              label: Text(l.aiSupplierAdd),
            ),
          ],
        ),
        for (final (i, item) in _items.indexed)
          Row(
            children: [
              SupplierMark(item.profile.endpoint),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Tooltip(
                  message: directory.label(i),
                  child: Text(directory.label(i), maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
              IconButton(
                key: ValueKey('ai-supplier-edit-$i'),
                tooltip: l.edit,
                onPressed: editable ? () => _openSupplier(i) : null,
                icon: Icon(AppIcons.edit_outlined, size: 18),
              ),
              IconButton(
                key: ValueKey('ai-supplier-delete-$i'),
                tooltip: l.aiSupplierDelete,
                onPressed: editable ? () => _deleteSupplier(i) : null,
                icon: Icon(AppIcons.delete_outline, size: 18),
              ),
            ],
          ),
      ],
    );
  }

  Widget _presets(bool locked) => Wrap(
    spacing: Space.xs,
    runSpacing: Space.xs,
    children: [
      for (final preset in SupplierPreset.values)
        OutlinedButton.icon(
          key: ValueKey('ai-preset-${preset.name}'),
          onPressed: locked
              ? null
              : () {
                  if (_protocol != preset.protocol || _endpoint.text != preset.endpoint) {
                    _key.clear();
                    _model.clear();
                  }
                  _name.text = preset.label;
                  _protocol = preset.protocol;
                  _endpoint.text = preset.endpoint;
                  _changed(identity: true);
                },
          icon: SupplierMark(preset.endpoint),
          label: Text(preset.label),
        ),
    ],
  );

  Widget _rolePicker(_ModelRole role, String label, int index, String value, bool locked) {
    final editing = _edit == index;
    final saved = editing ? null : _items[index].profile;
    final multi = _items.length > 1;
    void pick(int next, String model) => _selectModel(role, next, model);

    return AiModelPicker(
      key: ValueKey(role == _ModelRole.agent ? 'ai-config-model' : 'ai-config-${role.name}-model'),
      value: value,
      label: label,
      protocol: saved?.protocol ?? _protocol,
      endpoint: saved?.endpoint ?? _profile?.endpoint ?? _endpoint.text.trim(),
      credentialIdentity: saved?.identity ?? _catalogCredential,
      draftKey: editing && _key.text.isNotEmpty ? Secret(_key.text) : null,
      directory: multi ? _initial.providers : null,
      onPicked: pick,
      onChanged: locked || _adding || _duplicate || _draftProvider == null || (multi && (_dirty || _working))
          ? null
          : (model) => pick(index, model),
    );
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

  /// A device setting with its choices beside the name; a menu where the choices would not fit.
  Widget _choiceRow<T>(SettingDef<T> setting, String title, Map<T, String> labels, bool locked, {bool menu = false}) {
    final value = ref.watch(settingsProvider).get(setting);
    final onChanged = locked ? null : (T v) => ref.read(settingsProvider.notifier).set(setting, v);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: Space.xs),
      child: LayoutBuilder(
        builder: (context, constraints) => Row(
          children: [
            Expanded(child: Text(title)),
            const SizedBox(width: Space.md),
            if (menu || constraints.maxWidth < WorkspaceSize.toolPanel)
              AppSelect<T>(
                width: 132,
                value: value,
                options: [for (final entry in labels.entries) AppOption(entry.key, entry.value)],
                onChanged: onChanged,
              )
            else
              AppSegmented<T>(segments: labels, selected: value, onChanged: onChanged),
          ],
        ),
      ),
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
    final taskSteps = ref.watch(settingsProvider).get(SettingKeys.aiTaskSteps);
    final agentModel = _agent == _edit ? _model.text : _items[_agent].profile.model;
    final effectiveIndex = effective == null ? -1 : _initial.directory?.indexOf(effective) ?? -1;
    final follow = _reviewModel.isEmpty && effectiveIndex >= 0;
    final reviewIndex = _reviewModel.isNotEmpty
        ? _review
        : follow
        ? effectiveIndex
        : _agent;
    final reviewDefault = follow ? effective!.model : agentModel;
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    _saveController?.changed();
    final blocked = config.loadFailed;
    final locked = blocked || !_enabled || _conflict || (_editor && _working);
    final incomplete = _duplicate || ((_enabled || !_emptyProfile) && _profile == null && _dirty);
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
    List<Widget> supplierFields() => [
      if (_adding || _items.isEmpty) ...[_presets(locked), gap],
      AppFormField(
        label: l.aiSupplierName,
        child: TextFormField(
          key: const ValueKey('ai-supplier-name'),
          controller: _name,
          enabled: !locked,
          maxLength: 80,
          decoration: AppFormField.decoration(context)
              .copyWith(counterText: '', hintText: Uri.tryParse(_endpoint.text.trim())?.host),
          onChanged: (_) => _changed(),
        ),
      ),
      gap,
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
            errorText: _duplicate
                ? l.aiSupplierDuplicate
                : incomplete && _draftProvider == null && (!_adding || _endpoint.text.isNotEmpty)
                ? l.aiConfigEndpointInvalid
                : null,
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
          enabled: !locked && !_checking && !_keyError && !_duplicate && _draftProvider != null,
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
    ];
    if (_editor) {
      final canSave =
          !locked &&
          !_credentialBlocked &&
          _dirty &&
          !_duplicate &&
          _profile != null &&
          AiProviders.validName(_name.text.trim());
      return PopScope(
        canPop: !_working,
        child: AppDialog(
          width: WorkspaceSize.flyoutWide + Space.xxl * 3,
          title: Text(_adding ? l.aiSupplierAdd : l.aiSupplierEdit),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ...supplierFields(),
                AiModelPicker(
                  key: const ValueKey('ai-supplier-model'),
                  value: _model.text,
                  label: l.aiConfigModel,
                  protocol: _protocol,
                  endpoint: _endpoint.text.trim(),
                  credentialIdentity: _catalogCredential,
                  draftKey: _key.text.isEmpty ? null : Secret(_key.text),
                  onChanged: locked || _duplicate || _draftProvider == null
                      ? null
                      : (model) => setState(() => _model.text = model),
                ),
                gap,
                if (_error != null || _conflict) Text(_error ?? l.aiConfigConflict, style: errorStyle),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('ai-supplier-cancel'),
              onPressed: _working ? null : () => Navigator.pop(context),
              child: Text(l.cancel),
            ),
            FilledButton(
              key: const ValueKey('ai-supplier-save'),
              onPressed: canSave ? _save : null,
              child: Text(_adding ? l.aiSupplierAdd : l.save),
            ),
          ],
        ),
      );
    }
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
            if (_items.isEmpty) ...supplierFields() else ...[_supplierList(l, locked), gap],
            _rolePicker(_ModelRole.agent, l.aiConfigAgentModel, _agent, agentModel, locked),
            if (incomplete && _draftProvider != null && !ModelProfile.validModelId(_model.text.trim())) ...[
              const SizedBox(height: Space.xs),
              Text(l.aiConfigModelRequired, style: errorStyle),
            ],
            gap,
            _rolePicker(
              _ModelRole.review,
              l.aiConfigReviewModel,
              reviewIndex,
              _reviewModel.isEmpty ? reviewDefault : _reviewModel,
              locked,
            ),
            if (_reviewModel.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: locked || _working ? null : () => _selectModel(_ModelRole.review, _agent, ''),
                  child: Text(l.aiSupplierFollow),
                ),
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
            _rolePicker(_ModelRole.inline, l.aiConfigInlineModel, _inline, _inlineModel, locked),
            if (_inlineEnabled) ...[
              AppToggleRow(
                title: l.aiInlineCompatibility,
                value: ref.watch(settingsProvider).get(SettingKeys.aiInlineCompatibility),
                onChanged: locked
                    ? null
                    : (v) => ref.read(settingsProvider.notifier).set(SettingKeys.aiInlineCompatibility, v),
              ),
              _choiceRow(SettingKeys.aiTextStyle, l.aiTextStyle, {
                AiTextStyle.italicFaint: l.aiTextItalicFaint,
                AiTextStyle.italic: l.aiTextItalic,
                AiTextStyle.faint: l.aiTextFaint,
                AiTextStyle.plain: l.aiTextPlain,
              }, locked),
              _choiceRow(
                SettingKeys.aiTaskSteps,
                l.aiTaskSteps,
                {
                  for (final n in ({5, 12, 20, 30, 50, 100, taskSteps}.toList()..sort())) n: '$n',
                },
                locked,
                menu: true,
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
            _rolePicker(_ModelRole.completion, l.aiConfigCompletionModel, _completion, _completionModel, locked),
            if (_completionEnabled) ...[
              const SizedBox(height: Space.xs),
              _choiceRow(SettingKeys.aiCompletionSensitivity, l.aiCompletionSensitivity, {
                AiCompletionSensitivity.low: l.aiReasoningLow,
                AiCompletionSensitivity.medium: l.aiReasoningMedium,
                AiCompletionSensitivity.high: l.aiReasoningHigh,
              }, locked),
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
