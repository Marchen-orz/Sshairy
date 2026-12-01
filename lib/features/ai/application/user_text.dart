import '../../terminal/api.dart' show terminalAiSensitiveText;

/// User-written text for the AI, such as rules and host notes: lines that look like secrets are dropped and the rest
/// is bounded (docs/AI.md §4.4).
String? aiUserText(String? text, int limit) {
  if (text == null) return null;
  final kept = [
    for (final line in text.split('\n'))
      if (line.trim().isNotEmpty && !terminalAiSensitiveText(line)) line.trimRight(),
  ].join('\n');
  if (kept.isEmpty) return null;
  return kept.length > limit ? kept.substring(0, limit) : kept;
}
