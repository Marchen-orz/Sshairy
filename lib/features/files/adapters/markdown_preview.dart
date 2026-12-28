import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../../design/theme.dart';
import '../../../foundation/open_external.dart';

/// Scrollable rendered Markdown view used by the built-in editor's preview toggle.
class MarkdownPreview extends StatelessWidget {
  const MarkdownPreview(this.data, {super.key});

  final String data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final body = theme.textTheme.bodyMedium;
    final codeTint = scheme.primary.withValues(alpha: .14);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(Space.lg),
      child: MarkdownBody(
        data: data,
        selectable: true,
        fitContent: false,
        styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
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
        ),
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
    );
  }
}
