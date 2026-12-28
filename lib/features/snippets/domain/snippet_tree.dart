import 'snippet.dart';

/// A folder node in the tag-grouped snippet tree.
class SnippetFolder {
  SnippetFolder({
    required this.name,
    required List<String> path,
    required this.pathKey,
    required this.depth,
    required List<SnippetFolder> folders,
    required List<Snippet> snippets,
    required this.totalCount,
  }) : path = List.unmodifiable(path),
       folders = List.unmodifiable(folders),
       snippets = List.unmodifiable(snippets);

  final String name;
  final List<String> path;
  final String pathKey;
  final int depth;
  final List<SnippetFolder> folders;
  final List<Snippet> snippets;
  final int totalCount;
}

/// Tag-grouped snippet tree with top-level folders and untagged root snippets.
class SnippetTree {
  SnippetTree({required List<SnippetFolder> folders, required List<Snippet> rootSnippets})
    : folders = List.unmodifiable(folders),
      rootSnippets = List.unmodifiable(rootSnippets);

  final List<SnippetFolder> folders;
  final List<Snippet> rootSnippets;

  bool get isEmpty => folders.isEmpty && rootSnippets.isEmpty;
}

/// A visible row in a flattened snippet tree.
sealed class SnippetTreeRow {
  const SnippetTreeRow();
}

final class SnippetFolderRow extends SnippetTreeRow {
  const SnippetFolderRow({required this.folder, required this.expanded});

  final SnippetFolder folder;
  final bool expanded;
}

final class SnippetItemRow extends SnippetTreeRow {
  const SnippetItemRow({required this.snippet, required this.depth});

  final Snippet snippet;
  final int depth;
}

class _FolderBuilder {
  _FolderBuilder({required this.name, required this.path, required this.pathKey, required this.depth});

  final String name;
  final List<String> path;
  final String pathKey;
  final int depth;
  final Map<String, _FolderBuilder> folders = {};
  final List<Snippet> snippets = [];

  SnippetFolder build() {
    final builtFolders = [for (final child in folders.values) child.build()];
    var total = snippets.length;
    for (final child in builtFolders) {
      total += child.totalCount;
    }
    return SnippetFolder(
      name: name,
      path: path,
      pathKey: pathKey,
      depth: depth,
      folders: builtFolders,
      snippets: snippets,
      totalCount: total,
    );
  }
}

/// Trims and drops empty segments from raw [Snippet.tags].
List<String> normalizedSnippetTags(List<String> tags) => [
  for (final raw in tags)
    if (raw.trim() case final tag when tag.isNotEmpty) tag,
];

/// Parses a user-entered group path (`docker/compose`, `docker, compose`, etc.) into ordered unique segments.
List<String> parseSnippetGroupPath(String raw) =>
    raw.split(RegExp(r'[/\\,，\s]+')).map((s) => s.trim()).where((s) => s.isNotEmpty).toSet().toList();

/// Formats ordered group segments as a `/`-separated path for display and editing.
String formatSnippetGroupPath(List<String> path) => normalizedSnippetTags(path).join('/');

/// Whether [tags] starts with every segment of [prefix].
bool snippetPathHasPrefix(List<String> tags, List<String> prefix) {
  final normTags = normalizedSnippetTags(tags);
  final normPrefix = normalizedSnippetTags(prefix);
  if (normPrefix.isEmpty || normTags.length < normPrefix.length) return false;
  for (var i = 0; i < normPrefix.length; i++) {
    if (normTags[i] != normPrefix[i]) return false;
  }
  return true;
}

/// Replaces matching [from] prefix on [tags] with [to], deduplicating segments in order.
List<String> rewriteSnippetPathPrefix(List<String> tags, List<String> from, List<String> to) {
  final normTags = normalizedSnippetTags(tags);
  final normFrom = normalizedSnippetTags(from);
  if (normFrom.isEmpty || normTags.length < normFrom.length) return normTags;
  for (var i = 0; i < normFrom.length; i++) {
    if (normTags[i] != normFrom[i]) return normTags;
  }
  final normTo = normalizedSnippetTags(to);
  return {...normTo, ...normTags.skip(normFrom.length)}.toList();
}

/// Builds a multi-level folder tree from each snippet's ordered [Snippet.tags].
///
/// Snippets with no non-empty tags stay at [SnippetTree.rootSnippets].
SnippetTree buildSnippetTree(List<Snippet> snippets) {
  final topFolders = <String, _FolderBuilder>{};
  final rootSnippets = <Snippet>[];

  for (final snippet in snippets) {
    final segments = normalizedSnippetTags(snippet.tags);
    if (segments.isEmpty) {
      rootSnippets.add(snippet);
      continue;
    }

    var currentMap = topFolders;
    _FolderBuilder? current;
    final pathParts = <String>[];
    for (var depth = 0; depth < segments.length; depth++) {
      final segment = segments[depth];
      pathParts.add(segment);
      final pathKey = pathParts.join('\x00');
      final path = List<String>.of(pathParts);
      current = currentMap.putIfAbsent(
        segment,
        () => _FolderBuilder(name: segment, path: path, pathKey: pathKey, depth: depth),
      );
      currentMap = current.folders;
    }
    current!.snippets.add(snippet);
  }

  return SnippetTree(
    folders: [for (final builder in topFolders.values) builder.build()],
    rootSnippets: rootSnippets,
  );
}

/// Flattens [tree] into visible folder and snippet rows according to [isExpanded].
List<SnippetTreeRow> flattenSnippetTree(
  SnippetTree tree, {
  required bool Function(SnippetFolder folder) isExpanded,
}) {
  final rows = <SnippetTreeRow>[];

  void visit(SnippetFolder folder) {
    final expanded = isExpanded(folder);
    rows.add(SnippetFolderRow(folder: folder, expanded: expanded));
    if (!expanded) return;
    for (final child in folder.folders) {
      visit(child);
    }
    for (final snippet in folder.snippets) {
      rows.add(SnippetItemRow(snippet: snippet, depth: folder.depth + 1));
    }
  }

  for (final folder in tree.folders) {
    visit(folder);
  }
  for (final snippet in tree.rootSnippets) {
    rows.add(SnippetItemRow(snippet: snippet, depth: 0));
  }
  return rows;
}

/// Returns every folder in [tree] in depth-first order.
List<SnippetFolder> allSnippetFolders(SnippetTree tree) {
  final result = <SnippetFolder>[];
  void visit(SnippetFolder folder) {
    result.add(folder);
    for (final child in folder.folders) {
      visit(child);
    }
  }

  for (final folder in tree.folders) {
    visit(folder);
  }
  return result;
}

/// Returns all existing folder tag paths derived from [snippets] in depth-first order.
List<List<String>> collectSnippetTagPaths(List<Snippet> snippets) => [
  for (final folder in allSnippetFolders(buildSnippetTree(snippets))) folder.path,
];
