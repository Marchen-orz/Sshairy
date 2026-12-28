import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../../design/theme.dart';
import '../../../foundation/open_external.dart';
import '../../../l10n/app_localizations.dart';
import '../application/file_preview.dart';

/// Scrollable rendered Markdown view used by the built-in editor's preview toggle.
///
/// Large documents are capped at [maxMarkdownPreviewBytes] and split into viewport-lazily-built
/// chunks so toggling preview stays responsive without locking the UI thread.
class MarkdownPreview extends StatelessWidget {
  const MarkdownPreview(this.data, {super.key});

  final String data;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final body = theme.textTheme.bodyMedium;
    if (data.length > maxMarkdownPreviewBytes || utf8.encode(data).length > maxMarkdownPreviewBytes) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Text(
            l.previewMarkdownTooLarge,
            textAlign: TextAlign.center,
            style: body?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    final blocks = splitMarkdownBlocks(data);
    final codeTint = scheme.primary.withValues(alpha: .14);
    final styleSheet = MarkdownStyleSheet.fromTheme(theme).copyWith(
      p: body,
      h1: theme.textTheme.headlineSmall,
      h2: theme.textTheme.titleLarge,
      h3: theme.textTheme.titleMedium,
      h4: theme.textTheme.titleSmall,
      a: body?.copyWith(color: scheme.primary, decoration: TextDecoration.underline),
      // Selection is painted before text backgrounds, so this fill must stay translucent.
      code: mono(context, theme.textTheme.bodySmall).copyWith(backgroundColor: codeTint),
      codeblockDecoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(Radii.control),
      ),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
    );
    return ListView.builder(
      padding: const EdgeInsets.all(Space.lg),
      itemCount: blocks.length,
      itemBuilder: (context, index) => Padding(
        padding: EdgeInsets.only(bottom: index + 1 < blocks.length ? Space.sm : 0),
        child: MarkdownBody(
          data: blocks[index],
          selectable: true,
          fitContent: false,
          styleSheet: styleSheet,
          imageBuilder: (_, _, alt) => Text(alt ?? '', style: body?.copyWith(color: scheme.onSurfaceVariant)),
          onTapLink: (_, href, _) {
            final uri = href == null ? null : Uri.tryParse(href);
            if (uri == null ||
                !const {'http', 'https'}.contains(uri.scheme) ||
                uri.host.isEmpty ||
                uri.userInfo.isNotEmpty) {
              return;
            }
            unawaited(openExternal(uri.toString()));
          },
        ),
      ),
    );
  }
}
