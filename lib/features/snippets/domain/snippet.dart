import 'dart:convert';

/// Text is pasted through the guarded insert; keys are decoded escapes written to the shell as raw bytes.
enum SnippetKind { text, keys }

class Snippet {
  Snippet({
    required this.id,
    required this.label,
    required this.text,
    List<String> tags = const [],
    this.kind = SnippetKind.text,
  }) : tags = List.unmodifiable(tags);

  final String id, label, text;
  final List<String> tags;
  final SnippetKind kind;

  bool get isKeys => kind == SnippetKind.keys;

  void validate() {
    if (id.isEmpty || label.trim().isEmpty || text.isEmpty || utf8.encode(text).length > 65536) {
      throw ArgumentError('snippet');
    }
  }

  bool matches(String query) => query
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .every((word) => '$label $text ${tags.join(' ')}'.toLowerCase().contains(word));

  /// Text snippets omit the kind, so files and sync payloads stay readable by older versions.
  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'text': text,
    'tags': tags,
    if (kind != SnippetKind.text) 'kind': kind.name,
  };

  factory Snippet.fromJson(Map<String, dynamic> json) {
    final kind = json['kind'];
    final snippet = Snippet(
      id: json['id'] as String,
      label: json['label'] as String,
      text: json['text'] as String,
      tags: (json['tags'] as List<dynamic>? ?? const []).cast<String>(),
      // An unknown kind from a newer version reads as text, which only ever pastes.
      kind: SnippetKind.values.where((value) => value.name == kind).firstOrNull ?? SnippetKind.text,
    );
    snippet.validate();
    return snippet;
  }
}
