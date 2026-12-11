import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';

/// Asks where to save, then writes the Markdown; false when the user cancelled.
Future<bool> saveConversationMarkdown(String title, String markdown) async {
  final safe = title.replaceAll(RegExp(r'[\/:*?"<>|\x00-\x1f]+'), ' ').trim();
  final name =
      '${safe.isEmpty
          ? 'airy'
          : safe.length > 60
          ? safe.substring(0, 60)
          : safe}.md';
  final location = await getSaveLocation(
    suggestedName: name,
    acceptedTypeGroups: const [
      XTypeGroup(label: 'Markdown', extensions: ['md'], uniformTypeIdentifiers: ['net.daringfireball.markdown']),
    ],
  );
  final path = location?.path;
  if (path == null) return false;
  await File(path.toLowerCase().endsWith('.md') ? path : '$path.md')
      .writeAsString(markdown, encoding: utf8, flush: true);
  return true;
}
