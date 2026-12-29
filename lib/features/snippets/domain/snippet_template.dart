final _placeholder = RegExp(r'\$\{\{\s*(clipboard|date|time)\s*\}\}', caseSensitive: false);

/// Whether [text] references the `${{clipboard}}` template variable.
bool snippetNeedsClipboard(String text) =>
    _placeholder.allMatches(text).any((match) => match.group(1)!.toLowerCase() == 'clipboard');

/// Expands XTerminal-style `${{clipboard}}`, `${{date}}`, and `${{time}}` variables in one pass.
String expandSnippetTemplate(String text, {String clipboard = '', DateTime? now}) {
  if (!_placeholder.hasMatch(text)) return text;
  final current = now ?? DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  final date = '${current.year.toString().padLeft(4, '0')}-${two(current.month)}-${two(current.day)}';
  final time = '${two(current.hour)}:${two(current.minute)}:${two(current.second)}';
  return text.replaceAllMapped(
    _placeholder,
    (match) => switch (match.group(1)!.toLowerCase()) {
      'clipboard' => clipboard,
      'date' => date,
      'time' => time,
      _ => match.group(0)!,
    },
  );
}

/// Templates require guarded expansion and cannot be offered as literal completions.
bool snippetHasTemplate(String text) => _placeholder.hasMatch(text);
