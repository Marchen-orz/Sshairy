import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../design/floating_window.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../application/file_preview.dart';
import 'file_text.dart';

/// Opens [bytes] in a floating image preview window with zoom and pan.
Future<void> showImagePreview(
  BuildContext context, {
  Object? id,
  required String name,
  required Uint8List bytes,
}) => showFloatingWindow(
  context,
  id: ('imagePreview', id ?? Object()),
  label: name,
  builder: (context, _) => _ImagePreview(name: name, bytes: bytes),
);

/// Restores and raises the image preview already open for [id]; false when there is none.
bool revealImagePreview(Object id) => revealFloatingWindow(('imagePreview', id));

/// Opens a bounded read-only head/tail slice of a large text file in a floating window.
Future<void> showLargeTextPreview(
  BuildContext context, {
  Object? id,
  required String name,
  required TextPreviewData initial,
  required Future<TextPreviewData> Function(TextPreviewSlice slice) loadSlice,
}) => showFloatingWindow(
  context,
  id: ('textPreview', id ?? Object()),
  label: name,
  builder: (context, _) => _LargeTextPreview(name: name, initial: initial, loadSlice: loadSlice),
);

/// Restores and raises the large text preview already open for [id]; false when there is none.
bool revealLargeTextPreview(Object id) => revealFloatingWindow(('textPreview', id));

class _ImagePreview extends StatelessWidget {
  const _ImagePreview({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final small = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    const divider = Divider(height: 1, thickness: 1);
    return Column(
      key: const ValueKey('image-preview-window'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FloatingWindowBar(
          title: Tooltip(
            message: name,
            child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
        divider,
        Expanded(
          child: ColoredBox(
            color: scheme.surfaceContainerLowest,
            child: InteractiveViewer(
              minScale: 0.25,
              maxScale: 8,
              child: Center(
                child: Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  errorBuilder: (context, _, _) => Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.broken_image_outlined, size: 32, color: scheme.onSurfaceVariant),
                      const SizedBox(height: Space.sm),
                      Text(l.previewImageError, style: theme.textTheme.bodyMedium?.copyWith(color: scheme.error)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        divider,
        SizedBox(
          height: Space.xl,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Text(formatSize(bytes.length), style: small),
            ),
          ),
        ),
      ],
    );
  }
}

class _LargeTextPreview extends StatefulWidget {
  const _LargeTextPreview({required this.name, required this.initial, required this.loadSlice});

  final String name;
  final TextPreviewData initial;
  final Future<TextPreviewData> Function(TextPreviewSlice slice) loadSlice;

  @override
  State<_LargeTextPreview> createState() => _LargeTextPreviewState();
}

class _LargeTextPreviewState extends State<_LargeTextPreview> {
  late TextPreviewData _data = widget.initial;
  var _loading = false;
  String? _error;

  Future<void> _load(TextPreviewSlice slice) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final next = await widget.loadSlice(slice);
      if (mounted) setState(() => _data = next);
    } on Object catch (error) {
      if (mounted) setState(() => _error = fileError(AppLocalizations.of(context), error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Widget _tool(String label, IconData icon, VoidCallback? action, {required Key key, required bool active}) =>
      IconButton(
        key: key,
        tooltip: label,
        visualDensity: VisualDensity.compact,
        color: active ? Theme.of(context).colorScheme.primary : null,
        onPressed: action,
        icon: Icon(icon, size: Space.lg),
      );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final small = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    const divider = Divider(height: 1, thickness: 1);
    return Column(
      key: const ValueKey('large-text-preview-window'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FloatingWindowBar(
          title: Tooltip(
            message: widget.name,
            child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          actions: [
            _tool(
              l.previewHead,
              AppIcons.vertical_align_top,
              _loading ? null : () => _load(TextPreviewSlice.head),
              key: const ValueKey('large-preview-head'),
              active: _data.slice == TextPreviewSlice.head,
            ),
            _tool(
              l.previewTail,
              AppIcons.vertical_align_bottom,
              _loading ? null : () => _load(TextPreviewSlice.tail),
              key: const ValueKey('large-preview-tail'),
              active: _data.slice == TextPreviewSlice.tail,
            ),
          ],
        ),
        divider,
        if (_loading) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(Space.sm),
            child: SelectableText(
              _data.text,
              style: mono(context, theme.textTheme.bodyMedium),
            ),
          ),
        ),
        divider,
        SizedBox(
          height: Space.xl,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _error ?? l.previewLargeReadOnly(formatSize(_data.shownBytes), formatSize(_data.totalBytes)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _error != null ? small?.copyWith(color: scheme.error) : small,
                  ),
                ),
                Text(
                  _data.slice == TextPreviewSlice.head ? l.previewHead : l.previewTail,
                  style: small,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
