import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/form_field.dart';
import '../../../design/popup.dart';
import '../../../design/select.dart';
import '../../../design/theme.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/secret.dart';
import '../../../l10n/app_localizations.dart';
import '../../settings/api.dart';
import '../application/model_catalog.dart';
import 'supplier_mark.dart';
import '../domain/model.dart';
import '../domain/ai_providers.dart';

/// Settings and the composer use the same explicit, searchable provider directory.
class AiModelPicker extends ConsumerStatefulWidget {
  const AiModelPicker({
    super.key,
    required this.value,
    required this.onChanged,
    required ModelProtocol this.protocol,
    required this.endpoint,
    this.credentialIdentity,
    this.directory,
    this.onPicked,
    this.draftKey,
    this.compact = false,
    this.label,
    this.footer,
  }) : loadRemote = null;

  const AiModelPicker.remote({
    super.key,
    required this.value,
    required this.onChanged,
    required Future<List<String>> Function(CancellationToken) load,
  }) : loadRemote = load,
       compact = true,
       endpoint = '',
       protocol = null,
       credentialIdentity = null,
       directory = null,
       onPicked = null,
       draftKey = null,
       label = null,
       footer = null;

  final Future<List<String>> Function(CancellationToken)? loadRemote;
  final String value, endpoint;
  final ValueChanged<String>? onChanged;
  final AiProviders? directory;
  final void Function(int index, String model)? onPicked;

  final ModelProtocol? protocol;
  final String? credentialIdentity, label;
  final Secret? draftKey;
  final bool compact;

  /// Shown under the model list, for settings that belong to the chosen model.
  final WidgetBuilder? footer;

  @override
  ConsumerState<AiModelPicker> createState() => _AiModelPickerState();
}

class _AiModelPickerState extends ConsumerState<AiModelPicker> {
  final _anchor = GlobalKey();
  CancellationToken? _cancel;
  var _open = false;

  int get _index =>
      widget.directory?.items.indexWhere(
        (s) => s.profile.protocol == widget.protocol && s.profile.endpoint == widget.endpoint,
      ) ??
      -1;

  bool get _multiple => (widget.directory?.items.length ?? 0) > 1 && _index >= 0;

  @override
  void didUpdateWidget(AiModelPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.directory != widget.directory ||
        oldWidget.protocol != widget.protocol ||
        oldWidget.endpoint != widget.endpoint ||
        oldWidget.credentialIdentity != widget.credentialIdentity ||
        oldWidget.draftKey?.reveal() != widget.draftKey?.reveal() ||
        widget.onChanged == null) {
      _cancel?.cancel();
    }
  }

  @override
  void dispose() {
    _cancel?.cancel();
    super.dispose();
  }

  Future<void> _show() async {
    if (widget.onChanged == null || _cancel != null) return;
    final cancel = CancellationToken();
    _cancel = cancel;
    final value = widget.value, protocol = widget.protocol, endpoint = widget.endpoint;
    final credentialIdentity = widget.credentialIdentity, draftKey = widget.draftKey, footer = widget.footer;
    final directory = _multiple ? widget.directory : null;
    final initial = _index;
    var current = initial;
    Future<List<String>> load(CancellationToken token) {
      if (widget.loadRemote case final remote?) return remote(token);
      final other = current == initial ? null : directory!.items[current].profile;
      return ref
          .read(aiModelCatalogProvider)
          .list(
            protocol: other?.protocol ?? protocol!,
            endpoint: other?.endpoint ?? endpoint,
            credentialIdentity: other?.identity ?? credentialIdentity,
            draftKey: other == null ? draftKey : null,
            cancel: token,
          );
    }

    final anchor = anchorOf(_anchor.currentContext!);
    setState(() => _open = true);
    final selected = await showAnchoredPopup<String>(
      context: context,
      anchor: anchor,
      width: max(anchor.width, directory == null ? WorkspaceSize.toolPanelMin : WorkspaceSize.flyoutWide + Space.xxl),
      maxHeight: WorkspaceSize.toolPanel,
      builder: (_) => StatefulBuilder(
        builder: (context, update) {
          void choose(int index) {
            if (!cancel.isCancelled && index != current) update(() => current = index);
          }

          final models = _Models(
            key: ValueKey(current),
            load: load,
            value: current == initial ? value : '',
            fallback: directory?.items[current].profile.model,
            destination:
                directory?.items[current].profile.destination ??
                (protocol == null || credentialIdentity == null ? null : '${protocol.name} $endpoint'),
            cancel: cancel,
          );
          return PopupSurface(
            padding: const EdgeInsets.all(Space.sm),
            child: PopupKeys(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Flexible(
                    child: directory == null
                        ? models
                        : LayoutBuilder(
                            builder: (context, box) {
                              if (box.maxWidth < WorkspaceSize.flyout) {
                                return Column(
                                  children: [
                                    AppSelect<int>(
                                      key: const ValueKey('ai-model-supplier'),
                                      value: current,
                                      options: [
                                        for (var i = 0; i < directory.items.length; i++)
                                          AppOption(i, directory.label(i)),
                                      ],
                                      onChanged: choose,
                                    ),
                                    const SizedBox(height: Space.sm),
                                    Expanded(child: models),
                                  ],
                                );
                              }
                              return Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: min(WorkspaceSize.navigationExpanded, box.maxWidth * .34),
                                    child: ListView(
                                      primary: false,
                                      children: [
                                        for (var i = 0; i < directory.items.length; i++)
                                          PopupRow(
                                            key: ValueKey('ai-supplier-option-$i'),
                                            selected: current == i,
                                            onTap: () => choose(i),
                                            child: Tooltip(
                                              message: directory.label(i),
                                              child: Row(
                                                children: [
                                                  SupplierMark(directory.items[i].profile.endpoint),
                                                  const SizedBox(width: Space.sm),
                                                  Expanded(
                                                    child: Text(
                                                      directory.label(i),
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const VerticalDivider(width: Space.md),
                                  Expanded(child: models),
                                ],
                              );
                            },
                          ),
                  ),
                  if (footer != null) ...[const SizedBox(height: Space.xs), footer(context)],
                ],
              ),
            ),
          );
        },
      ),
    );
    if (mounted) {
      setState(() => _open = false);
      if (!cancel.isCancelled && selected != null) {
        if (directory != null && widget.onPicked != null) {
          widget.onPicked!(current, selected);
        } else {
          widget.onChanged?.call(selected);
        }
      }
    }
    cancel.cancel();
    if (identical(_cancel, cancel)) _cancel = null;
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final enabled = widget.onChanged != null && (widget.loadRemote != null || widget.endpoint.trim().isNotEmpty);
    final label = widget.value.isEmpty
        ? l.aiConfigModel
        : _multiple
        ? widget.compact
              ? '${widget.value} · ${widget.directory!.label(_index)}'
              : '${widget.directory!.label(_index)} · ${widget.value}'
        : widget.value;
    if (!widget.compact) {
      final field = Tooltip(
        message: label,
        child: AppFieldButton(
          fieldKey: _anchor,
          icon: AppIcons.auto_awesome_outlined,
          text: widget.value.isEmpty ? null : label,
          hint: l.aiConfigModel,
          open: _open,
          onPressed: enabled ? _show : null,
        ),
      );
      return widget.label == null ? field : AppFormField(label: widget.label!, child: field);
    }
    final button = TextButton(
      key: _anchor,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, WorkspaceSize.tabHeight),
        padding: const EdgeInsets.symmetric(horizontal: Space.xs),
        visualDensity: VisualDensity.standard,
        alignment: Alignment.centerLeft,
        foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: enabled ? _show : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.auto_awesome_outlined, size: 14),
          const SizedBox(width: Space.xs),
          Flexible(child: _CompactLabel(label)),
          const SizedBox(width: Space.xs),
          Icon(AppIcons.keyboard_arrow_down_rounded, size: 16),
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.label != null) ...[
          Text(widget.label!, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: Space.xs),
        ],
        Tooltip(message: label, child: button),
      ],
    );
  }
}

/// Keep the model suffix and supplier visible without changing text direction.
class _CompactLabel extends StatelessWidget {
  const _CompactLabel(this.label);
  final String label;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final style = DefaultTextStyle.of(context).style;
      final painter = TextPainter(
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      );
      bool fits(String text) {
        painter.text = TextSpan(text: text, style: style);
        painter.layout();
        return painter.width <= constraints.maxWidth;
      }

      try {
        if (fits(label)) return Text(label, maxLines: 1);
        final chars = label.characters.toList();
        int low = 0, high = chars.length;
        while (low < high) {
          final mid = (low + high) ~/ 2;
          if (fits('…${chars.skip(mid).join()}')) {
            high = mid;
          } else {
            low = mid + 1;
          }
        }
        return Text('…${chars.skip(low).join()}', maxLines: 1, softWrap: false, semanticsLabel: label);
      } finally {
        painter.dispose();
      }
    },
  );
}

class _Models extends ConsumerStatefulWidget {
  const _Models({
    super.key,
    required this.load,
    required this.value,
    required this.cancel,
    this.fallback,
    this.destination,
  });

  final String? fallback, destination;
  final Future<List<String>> Function(CancellationToken) load;
  final String value;
  final CancellationToken cancel;

  @override
  ConsumerState<_Models> createState() => _ModelsState();
}

class _ModelsState extends ConsumerState<_Models> {
  bool _writing = false, _writeFailed = false;

  Future<void> _favorite(String model) async {
    if (_writing) return;
    final dest = widget.destination!;
    final all = {...ref.read(settingsProvider).get(SettingKeys.aiFavoriteModels)};
    final models = [...?all[dest]];
    if (!models.remove(model)) models.insert(0, model);
    if (models.isEmpty) {
      all.remove(dest);
    } else {
      all[dest] = models;
    }
    setState(() {
      _writing = true;
      _writeFailed = false;
    });
    try {
      await ref.read(settingsProvider.notifier).set(SettingKeys.aiFavoriteModels, all);
    } on Object {
      _writeFailed = true;
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  final _search = TextEditingController();
  CancellationToken? _request;
  var _models = <String>[];
  var _loading = true;
  ModelFailure? _failure;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.cancel.whenCancelled.then((_) {
        _request?.cancel();
        if (mounted) setState(() => _models = []);
      }),
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    _request?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (widget.cancel.isCancelled) return;
    final generation = ++_generation;
    _request?.cancel();
    final cancel = CancellationToken();
    _request = cancel;
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final models = await widget.load(cancel);
      if (!mounted || generation != _generation || widget.cancel.isCancelled) {
        return;
      }
      setState(() => _models = models);
    } on Object catch (error) {
      if (!mounted || generation != _generation || widget.cancel.isCancelled) {
        return;
      }
      setState(() => _failure = error is ModelFailure ? error : const ModelFailure('modelCatalogFailed'));
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  String _reason(AppLocalizations l, ModelFailure failure) => switch (failure.code) {
    'modelCatalogHttp' when failure.statusCode != null => l.aiModelsLoadHttp('${failure.statusCode}'),
    'modelCatalogTimedOut' => l.aiModelsLoadTimedOut,
    _ => l.aiModelsLoadFailed,
  };

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final query = _search.text.trim();
    final matches = _models.where((model) => model.toLowerCase().contains(query.toLowerCase())).toList();
    if (widget.value.isNotEmpty &&
        !matches.contains(widget.value) &&
        widget.value.toLowerCase().contains(query.toLowerCase())) {
      matches.insert(0, widget.value);
    }
    final fallback = widget.fallback;
    if (fallback != null && !matches.contains(fallback) && fallback.toLowerCase().contains(query.toLowerCase())) {
      matches.add(fallback);
    }
    final favorites = widget.destination == null
        ? const <String>[]
        : ref.watch(settingsProvider.select((s) => s.get(SettingKeys.aiFavoriteModels)[widget.destination])) ??
              const <String>[];
    final pinned = favorites
        .where((m) => ModelProfile.validModelId(m) && m.toLowerCase().contains(query.toLowerCase()))
        .toSet();
    matches.removeWhere(pinned.contains);
    matches.insertAll(0, pinned);
    final custom = ModelProfile.validModelId(query) && !matches.contains(query);
    final available = !widget.cancel.isCancelled;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('ai-model-search'),
                controller: _search,
                autofocus: true,
                enabled: available,
                maxLength: 256,
                decoration: InputDecoration(
                  hintText: l.aiModelSearch,
                  prefixIcon: Icon(AppIcons.search_rounded, size: 18),
                  counterText: '',
                  isDense: true,
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) {
                  if (available && ModelProfile.validModelId(query) && _search.value.composing.isCollapsed) {
                    Navigator.pop(context, query);
                  }
                },
              ),
            ),
            IconButton(
              tooltip: l.aiModelsRefresh,
              onPressed: available && !_loading ? _load : null,
              icon: Icon(AppIcons.refresh_rounded, size: 17),
            ),
          ],
        ),
        const SizedBox(height: Space.sm),
        if (_loading) const LinearProgressIndicator(),
        if (_writeFailed) Text(l.aiFavoriteSaveFailed),
        if (_failure case final failure?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: Space.sm),
            child: Text(_reason(l, failure), style: Theme.of(context).textTheme.bodySmall),
          ),
        Flexible(
          child: ListView.builder(
            primary: false,
            shrinkWrap: true,
            itemCount: matches.length + (custom ? 1 : 0),
            itemBuilder: (context, index) {
              final model = index < matches.length ? matches[index] : query;
              return PopupRow(
                key: ValueKey('ai-model-option-$model'),
                selected: model == widget.value,
                onTap: available ? () => Navigator.pop(context, model) : null,
                child: Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: Space.sm),
                        child: Text(
                          index < matches.length ? model : l.aiModelCustom(model),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (widget.destination != null)
                      IconButton(
                        key: ValueKey('ai-model-favorite-$model'),
                        tooltip: pinned.contains(model) ? l.aiModelUnfavorite : l.aiModelFavorite,
                        icon: Icon(AppIcons.star_rounded, size: 16),
                        color: pinned.contains(model)
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: .72),
                        visualDensity: VisualDensity.compact,
                        onPressed: available && !_writing ? () => _favorite(model) : null,
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        if (!_loading && matches.isEmpty && !custom)
          Padding(padding: const EdgeInsets.all(Space.sm), child: Text(l.aiModelsEmpty)),
      ],
    );
  }
}
