import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/snippets/application/snippets.dart';
import 'package:sshairy/features/snippets/domain/snippet.dart';
import 'package:sshairy/features/snippets/domain/snippet_template.dart';
import 'package:sshairy/features/terminal/api.dart';

class _MemorySnippets extends Snippets {
  _MemorySnippets(this.items);

  final List<Snippet> items;

  @override
  List<Snippet> build() => items;
}

void main() {
  test('snippetNeedsClipboard detects clipboard placeholders only', () {
    expect(snippetNeedsClipboard(r'grep -rn "${{clipboard}}"'), isTrue);
    expect(snippetNeedsClipboard(r'echo ${{ CLIPBOARD }}'), isTrue);
    expect(snippetNeedsClipboard(r'echo ${{date}} ${{time}}'), isFalse);
    expect(snippetNeedsClipboard('ls -la'), isFalse);
  });

  test('expandSnippetTemplate expands clipboard, date, and time in a single pass', () {
    final now = DateTime(2026, 12, 29, 3, 4, 5);
    expect(
      expandSnippetTemplate(
        r'docker logs --since "${{date}}T00:00:00" --until "${{date}}T${{time}}" ${{clipboard}} ${{ clipboard }}',
        clipboard: r'api-${{date}}',
        now: now,
      ),
      r'docker logs --since "2026-12-29T00:00:00" --until "2026-12-29T03:04:05" api-${{date}} api-${{date}}',
    );
    expect(expandSnippetTemplate('plain text', clipboard: 'ignored', now: now), 'plain text');
  });

  test('Snippets.insert expands clipboard lazily and skips reading when not needed', () async {
    var clipboardReads = 0;
    String? inserted;
    final container = ProviderContainer(
      overrides: [
        snippetsProvider.overrideWith(
          () => _MemorySnippets([
            Snippet(id: 'grep', label: 'Grep', text: r'grep -rn "${{clipboard}}"'),
            Snippet(id: 'plain', label: 'Plain', text: 'pwd'),
            Snippet(id: 'keys', label: 'Keys', text: r'\x03', kind: SnippetKind.keys),
          ]),
        ),
        snippetClipboardProvider.overrideWithValue(() async {
          clipboardReads++;
          return 'needle';
        }),
        snippetInsertionProvider.overrideWithValue((text, {required run, cancel}) async {
          inserted = text;
          return InsertResult.sent;
        }),
      ],
    );
    addTearDown(container.dispose);

    final snippets = container.read(snippetsProvider.notifier);
    expect(await snippets.insert('plain'), InsertResult.sent);
    expect(inserted, 'pwd');
    expect(clipboardReads, 0);

    expect(await snippets.send('grep'), InsertResult.sent);
    expect(inserted, 'grep -rn "needle"');
    expect(clipboardReads, 1);

    expect(await snippets.insert('keys'), InsertResult.rejected);
    expect(clipboardReads, 1);
  });

  test('Snippets.insert falls back to empty string when clipboard throws', () async {
    String? inserted;
    final container = ProviderContainer(
      overrides: [
        snippetsProvider.overrideWith(
          () => _MemorySnippets([Snippet(id: 'find', label: 'Find', text: r'find -name "${{clipboard}}"')]),
        ),
        snippetClipboardProvider.overrideWithValue(() async => throw StateError('unavailable')),
        snippetInsertionProvider.overrideWithValue((text, {required run, cancel}) async {
          inserted = text;
          return InsertResult.sent;
        }),
      ],
    );
    addTearDown(container.dispose);

    expect(await container.read(snippetsProvider.notifier).insert('find'), InsertResult.sent);
    expect(inserted, 'find -name ""');
  });
}
