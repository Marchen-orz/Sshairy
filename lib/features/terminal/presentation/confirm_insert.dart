import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../design/dialog.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../domain/insertion.dart';

Future<String?> confirmTerminalInsert(BuildContext context, InsertPreview preview) async {
  if (!context.mounted || (preview.cancellation?.isCancelled ?? false)) return null;
  final navigator = Navigator.of(context, rootNavigator: true);
  // A route of our own rather than showAppDialog, so cancellation can remove it.
  final route = DialogRoute<String?>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: Theme.of(context).brightness == Brightness.dark ? .5 : .28),
    builder: (context) => _ConfirmInsertDialog(preview: preview),
  );
  var completed = false;
  final result = navigator.push(route);
  unawaited(
    preview.cancellation?.whenCancelled.then((_) {
      if (!completed && route.isActive && navigator.mounted) navigator.removeRoute(route, null);
    }),
  );
  try {
    return await result;
  } finally {
    completed = true;
  }
}

class _ConfirmInsertDialog extends StatefulWidget {
  const _ConfirmInsertDialog({required this.preview});

  final InsertPreview preview;

  @override
  State<_ConfirmInsertDialog> createState() => _ConfirmInsertDialogState();
}

class _ConfirmInsertDialogState extends State<_ConfirmInsertDialog> {
  late final TextEditingController? _controller = widget.preview.editable
      ? TextEditingController(text: widget.preview.text)
      : null;
  bool _hovered = false;

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final preview = widget.preview;
    final theme = Theme.of(context);
    final style = mono(context, theme.textTheme.bodyMedium);
    final field = theme.inputDecorationTheme;
    final outline = field.enabledBorder! as OutlineInputBorder;
    final quiet = theme.colorScheme.onSurface.withValues(alpha: .04);
    final controller = _controller;
    return AppDialog(
      width: 568,
      title: Text(preview.target),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 240),
        child: controller != null
            // Reads as a plain block until hovered; a click turns it into a field with the caret where it landed.
            ? MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: TextField(
                  controller: controller,
                  maxLines: null,
                  autocorrect: false,
                  enableSuggestions: false,
                  // Text pasted here is sent without another preview, so hidden control characters never get in.
                  inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'[\x00-\x08\x0B-\x1F\x7F-\x9F]'))],
                  style: style,
                  decoration: InputDecoration(
                    isCollapsed: true,
                    contentPadding: const EdgeInsets.all(Space.sm),
                    hoverColor: quiet,
                    fillColor: WidgetStateColor.resolveWith(
                      (states) => states.contains(WidgetState.focused)
                          ? WidgetStateProperty.resolveAs(field.fillColor!, states)
                          : quiet,
                    ),
                    enabledBorder: _hovered
                        ? outline
                        : OutlineInputBorder(
                            borderRadius: outline.borderRadius,
                            borderSide: const BorderSide(color: Colors.transparent),
                          ),
                  ),
                ),
              )
            : DecoratedBox(
                decoration: BoxDecoration(color: quiet, borderRadius: outline.borderRadius),
                child: SingleChildScrollView(
                  // An outlined field also insets its text by the border's gap.
                  padding: EdgeInsets.symmetric(horizontal: Space.sm + outline.gapPadding, vertical: Space.sm),
                  child: SelectableText(preview.visibleText, style: style),
                ),
              ),
      ),
      actions: [
        TextButton(autofocus: true, onPressed: () => Navigator.pop(context, null), child: Text(l.cancel)),
        if (controller != null)
          ListenableBuilder(
            listenable: controller,
            builder: (context, _) => FilledButton(
              onPressed: controller.text.isEmpty ? null : () => Navigator.pop(context, controller.text),
              child: Text(preview.run ? l.runSnippet : l.paste),
            ),
          )
        else
          FilledButton(
            onPressed: () => Navigator.pop(context, preview.text),
            child: Text(preview.run ? l.runSnippet : l.paste),
          ),
      ],
    );
  }
}
