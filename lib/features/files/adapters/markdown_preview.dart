import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../../../design/theme.dart';
import '../../../foundation/open_external.dart';
import '../../../l10n/app_localizations.dart';
import '../application/file_preview.dart';

/// Parses [source] as one document, so numbering and reference links resolve across it, and cuts long lists and
/// tables into pieces of at most [maxItems] entries that can be laid out one at a time.
List<md.Element> parseMarkdownBlocks(String source, {int maxItems = 20}) {
  final document = md.Document(extensionSet: md.ExtensionSet.gitHubFlavored, encodeHtml: false);
  final blocks = <md.Element>[];
  for (final node in document.parseLines(const LineSplitter().convert(source))) {
    final block = node is md.Element ? node : md.Element('p', [node]);
    final children = block.children ?? const <md.Node>[];
    final body = block.tag == 'table' ? children.whereType<md.Element>().where((e) => e.tag == 'tbody').firstOrNull : null;
    final items = switch (block.tag) {
      'ul' || 'ol' => children,
      'table' => body?.children ?? const <md.Node>[],
      _ => const <md.Node>[],
    };
    if (items.length <= maxItems) {
      blocks.add(block);
      continue;
    }
    final first = int.tryParse(block.attributes['start'] ?? '') ?? 1;
    for (var at = 0; at < items.length; at += maxItems) {
      final part = items.skip(at).take(maxItems).toList();
      blocks.add(
        body == null
            ? (md.Element(block.tag, part)
                ..attributes.addAll(block.attributes)
                ..attributes.addAll({if (block.tag == 'ol') 'start': '${first + at}'}))
            : md.Element('table', [
                if (at == 0) ...children.where((e) => e != body),
                md.Element('tbody', part),
              ]),
      );
    }
  }
  return blocks;
}

/// Whether [block] carries on the table cut off in the piece before it.
bool _continuesTable(md.Element block) =>
    block.tag == 'table' && (block.children?.firstOrNull as md.Element?)?.tag == 'tbody';

/// Scrollable rendered Markdown view used by the built-in editor's preview toggle.
///
/// Documents are capped at [maxMarkdownPreviewBytes]; only the blocks near the viewport are built.
class MarkdownPreview extends StatefulWidget {
  const MarkdownPreview(this.data, {super.key});

  final String data;

  static bool fits(String data) =>
      data.length <= maxMarkdownPreviewBytes && utf8.encode(data).length <= maxMarkdownPreviewBytes;

  @override
  State<MarkdownPreview> createState() => _MarkdownPreviewState();
}

class _MarkdownPreviewState extends State<MarkdownPreview> {
  /// Null when the document is too large to render.
  late List<md.Element>? _blocks = _parse();

  List<md.Element>? _parse() {
    final data = widget.data;
    if (!MarkdownPreview.fits(data)) return null;
    return parseMarkdownBlocks(data);
  }

  @override
  void didUpdateWidget(MarkdownPreview old) {
    super.didUpdateWidget(old);
    if (old.data != widget.data) _blocks = _parse();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final body = theme.textTheme.bodyMedium;
    final blocks = _blocks;
    if (blocks == null) {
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

    final codeTint = scheme.primary.withValues(alpha: .14);
    final line = BorderSide(color: scheme.outlineVariant);
    final styleSheet = MarkdownStyleSheet.fromTheme(theme).copyWith(
      textScaler: MediaQuery.textScalerOf(context),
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
      horizontalRuleDecoration: BoxDecoration(border: Border(top: line)),
      tableBorder: TableBorder.all(color: scheme.outlineVariant),
    );
    // The piece before already drew the line between them.
    final continued = styleSheet.copyWith(
      tableBorder: TableBorder(left: line, right: line, bottom: line, horizontalInside: line, verticalInside: line),
    );
    return ListView.builder(
      padding: const EdgeInsets.all(Space.lg),
      itemCount: blocks.length,
      itemBuilder: (context, index) {
        final last = index + 1 == blocks.length;
        return Padding(
          padding: EdgeInsets.only(bottom: last || _continuesTable(blocks[index + 1]) ? 0 : Space.sm),
          child: _MarkdownBlock(blocks[index], _continuesTable(blocks[index]) ? continued : styleSheet),
        );
      },
    );
  }
}

class _MarkdownBlock extends StatefulWidget {
  const _MarkdownBlock(this.block, this.styleSheet);

  final md.Element block;
  final MarkdownStyleSheet styleSheet;

  @override
  State<_MarkdownBlock> createState() => _MarkdownBlockState();
}

class _MarkdownBlockState extends State<_MarkdownBlock> implements MarkdownBuilderDelegate {
  final _links = <GestureRecognizer>[];
  late List<Widget> _children = _render();

  List<Widget> _render() {
    _disposeLinks();
    final style = widget.styleSheet;
    return MarkdownBuilder(
      delegate: this,
      selectable: true,
      styleSheet: style,
      imageDirectory: null,
      // Images never load.
      imageBuilder: (_, _, alt) =>
          Text(alt ?? '', style: style.p?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
      checkboxBuilder: null,
      bulletBuilder: null,
      builders: const {},
      paddingBuilders: const {},
      listItemCrossAxisAlignment: MarkdownListItemCrossAxisAlignment.baseline,
      contextMenuBuilder: (_, state) => AdaptiveTextSelectionToolbar.editableText(editableTextState: state),
    ).build([widget.block]);
  }

  void _disposeLinks() {
    for (final link in _links) {
      link.dispose();
    }
    _links.clear();
  }

  @override
  void didUpdateWidget(_MarkdownBlock old) {
    super.didUpdateWidget(old);
    if (old.block != widget.block || old.styleSheet != widget.styleSheet) _children = _render();
  }

  @override
  void dispose() {
    _disposeLinks();
    super.dispose();
  }

  @override
  GestureRecognizer createLink(String text, String? href, String title) {
    final link = TapGestureRecognizer()
      ..onTap = () {
        final uri = href == null ? null : Uri.tryParse(href);
        if (uri == null ||
            !const {'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          return;
        }
        unawaited(openExternal(uri.toString()));
      };
    _links.add(link);
    return link;
  }

  @override
  TextSpan formatText(MarkdownStyleSheet styleSheet, String code) =>
      TextSpan(style: styleSheet.code, text: code.replaceAll(RegExp(r'\n$'), ''));

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: _children);
}
