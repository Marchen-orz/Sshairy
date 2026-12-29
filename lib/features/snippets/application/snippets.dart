import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/cancellation.dart';
import '../../../foundation/data_dir.dart';
import '../../../foundation/json_file.dart';
import '../../terminal/api.dart';
import '../../settings/api.dart';
import '../domain/snippet.dart';
import '../domain/snippet_template.dart';
import '../domain/snippet_tree.dart';
import '../domain/key_sequence.dart';

typedef InsertSnippet = Future<InsertResult> Function(
  Future<String?> Function() resolveText, {
  required bool run,
  CancellationToken? cancel,
});
typedef ReadSnippetClipboard = Future<String?> Function();
final snippetInsertionProvider = Provider<InsertSnippet>(
  (_) =>
      (text, {required run, cancel}) async => InsertResult.unavailable,
);
final snippetClipboardProvider = Provider<ReadSnippetClipboard>(
  (_) =>
      () async => null,
);
final quickBarSequenceSenderProvider = Provider<InsertResult Function(List<int> bytes)>(
  (_) =>
      (_) => InsertResult.unavailable,
);
final snippetsProvider = NotifierProvider<Snippets, List<Snippet>>(Snippets.new);

class Snippets extends Notifier<List<Snippet>> {
  late final _file = JsonFile(
    '${ref.read(dataDirProvider)}/snippets.json',
    backups: true,
    validate: (json) {
      if (json['snippets'] is! List) throw const FormatException('invalid snippets');
      final ids = <String>{};
      for (final entry in json['snippets'] as List) {
        final snippet = Snippet.fromJson((entry as Map).cast<String, dynamic>());
        snippet.validate();
        if (!ids.add(snippet.id)) throw const FormatException('duplicate snippet');
      }
    },
  );
  Future<void> _pending = Future.value();

  /// The file behind this state, for restoring a snapshot from settings.
  JsonFile get storage => _file;

  @override
  List<Snippet> build() => [
    for (final entry in _file.read()?['snippets'] as List<dynamic>? ?? const [])
      Snippet.fromJson(entry as Map<String, dynamic>),
  ];

  Future<void> get saved => _pending.then((_) => _file.idle);
  Snippet? byId(String id) => state.where((s) => s.id == id).firstOrNull;

  /// Sends a snippet the way its kind says: text through the guarded paste, keys as raw decoded bytes.
  ///
  /// Throws [KeySequenceFormatException] for a key snippet whose escapes no longer decode.
  Future<InsertResult> send(String id, {CancellationToken? cancel}) async {
    if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
    final snippet = byId(id);
    if (snippet == null) return InsertResult.unavailable;
    if (!snippet.isKeys) return insert(id, run: false, cancel: cancel);
    return ref.read(quickBarSequenceSenderProvider)(decodeKeySequence(snippet.text));
  }

  Future<void> _change(List<Snippet> Function() change) {
    final next = _pending.then((_) async {
      final items = change();
      await _file.write({
        'schemaVersion': 1,
        'snippets': [for (final s in items) s.toJson()],
      });
      state = List.unmodifiable(items);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> save(Snippet snippet) => _change(() {
    snippet.validate();
    final index = state.indexWhere((s) => s.id == snippet.id);
    return index < 0 ? [...state, snippet] : ([...state]..[index] = snippet);
  });

  /// Also unpins the snippet and clears its key, so the bar never keeps a dead entry.
  Future<void> delete(String id) async {
    await _change(() => state.where((s) => s.id != id).toList());
    final settings = ref.read(settingsProvider.notifier);
    final bar = ref.read(settingsProvider).get(SettingKeys.quickBar);
    if (bar.isPinned(id) || bar.shortcuts.containsKey(id)) await settings.set(SettingKeys.quickBar, bar.without(id));
  }

  /// Atomically renames or moves every snippet under group prefix [from] to [to].
  Future<int> renameGroup(List<String> from, List<String> to) async {
    final source = normalizedSnippetTags(from);
    if (source.isEmpty) return 0;
    final target = normalizedSnippetTags(to);
    var updated = 0;
    await _change(
      () => [
        for (final snippet in state)
          if (snippetPathHasPrefix(snippet.tags, source))
            () {
              updated++;
              return Snippet(
                id: snippet.id,
                label: snippet.label,
                text: snippet.text,
                tags: rewriteSnippetPathPrefix(snippet.tags, source, target),
                kind: snippet.kind,
              );
            }()
          else
            snippet,
      ],
    );
    return updated;
  }

  /// Moves every snippet under [path] up one group level (or to root when top-level), keeping all snippets.
  Future<int> dissolveGroup(List<String> path) {
    final source = normalizedSnippetTags(path);
    if (source.isEmpty) return Future.value(0);
    return renameGroup(source, source.sublist(0, source.length - 1));
  }

  /// Replaces every snippet with a WebDAV merge result (docs/WEBDAV_SYNC.md §3), keeping the local order.
  Future<void> replaceSynced(List<Snippet> incoming) => _change(() {
    for (final s in incoming) {
      s.validate();
    }
    final position = {for (final (i, s) in state.indexed) s.id: i};
    final kept = incoming.where((s) => position.containsKey(s.id)).toList()
      ..sort((a, b) => position[a.id]!.compareTo(position[b.id]!));
    return [...kept, ...incoming.where((s) => !position.containsKey(s.id))];
  });

  /// Merges snippets synced from a paired desktop without deleting local-only snippets.
  Future<int> mergeSynced(List<Snippet> incoming) async {
    var count = 0;
    await _change(() {
      final byId = {for (final s in state) s.id: s};
      for (final s in incoming) {
        s.validate();
        byId[s.id] = s;
        count++;
      }
      return byId.values.toList();
    });
    return count;
  }

  /// Pastes a text snippet, expanding `${{clipboard}}`, `${{date}}`, and `${{time}}`.
  /// Key snippets are refused: pasting would type their escapes literally.
  Future<InsertResult> insert(String id, {bool run = false, CancellationToken? cancel}) async {
    if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
    final snippet = byId(id);
    if (snippet == null) return InsertResult.unavailable;
    if (snippet.isKeys) return InsertResult.rejected;
    final insert = ref.read(snippetInsertionProvider);
    final readClipboard = ref.read(snippetClipboardProvider);
    return insert(
      () async {
        if (!ref.mounted || (cancel?.isCancelled ?? false)) return null;
        var clipboard = '';
        if (snippetNeedsClipboard(snippet.text)) {
          final value = await readClipboard();
          if (value == null || value.isEmpty) return null;
          clipboard = value;
        }
        if (!ref.mounted || (cancel?.isCancelled ?? false)) return null;
        return expandSnippetTemplate(snippet.text, clipboard: clipboard);
      },
      run: run,
      cancel: cancel,
    );
  }
}
