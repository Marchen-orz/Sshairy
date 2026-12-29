import 'dart:async';
import 'dart:typed_data';

import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/foundation/cancellation.dart';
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

class _Channel implements ShellChannel {
  final output = StreamController<Uint8List>.broadcast();
  final completed = Completer<void>();
  final writes = <List<int>>[];
  @override
  Stream<Uint8List> get stdout => output.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => completed.future;
  @override
  void write(Uint8List bytes) => writes.add(bytes.toList());
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (!completed.isCompleted) completed.complete();
    unawaited(output.close());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'resolved insertion checks target, rejects empty/failure, confirms expanded text and cancels stale input',
    () async {
      final channel = _Channel();
      final session = TerminalSession.remote(
        const SessionId('template'),
        const LinkTerminalTarget(
          peerId: 'p',
          peerName: 'P',
          remoteId: 'r',
          title: 'Shell',
          targetLabel: 'Shell',
          kind: LinkTerminalKind.mirror,
        ),
        (_, _) async => channel,
      );

      var reads = 0;
      Future<String?> resolve() async {
        reads++;
        return 'pwd';
      }

      expect(await session.insertResolved(resolve), InsertResult.unavailable);
      expect(reads, 0);
      unawaited(session.connect());
    await Future<void>.delayed(Duration.zero);
      expect(session.canInsert, isTrue);
      expect(await session.insertResolved(() async => throw StateError('clipboard')), InsertResult.rejected);
      for (final value in <String?>[null, '']) {
        expect(await session.insertResolved(() async => value, run: true), InsertResult.rejected);
      }
      expect(channel.writes, isEmpty);
      InsertPreview? preview;
      expect(
        await session.insertResolved(
          () async => 'echo one\necho two',
          run: true,
          confirm: (p) async {
            preview = p;
            return false;
          },
        ),
        InsertResult.rejected,
      );
      expect(preview!.text, 'echo one\necho two');
      expect(preview!.run, isTrue);
      final cancel = CancellationToken();
      final pending = Completer<String?>();
      final insertion = session.insertResolved(() => pending.future, cancel: cancel);
      cancel.cancel();
      pending.complete('pwd');
      expect(await insertion, InsertResult.cancelled);
      final stale = Completer<String?>();
      final old = session.insertResolved(() => stale.future);
      session.close();
      stale.complete('pwd');
      expect(await old, InsertResult.stale);
      expect(channel.writes, isEmpty);
    },
  );

  for (final dispose in [false, true]) {
    test('clipboard wait stops after ${dispose ? 'disposal' : 'cancellation'}', () async {
      final pending = Completer<String?>();
      final cancel = CancellationToken();
      String? resolved;
      final container = ProviderContainer(
        overrides: [
          snippetsProvider.overrideWith(
            () => _MemorySnippets([Snippet(id: 's', label: 'S', text: r'echo ${{clipboard}}')]),
          ),
          snippetClipboardProvider.overrideWithValue(() => pending.future),
          snippetInsertionProvider.overrideWithValue((resolve, {required run, cancel}) async {
            resolved = await resolve();
            return resolved == null ? InsertResult.rejected : InsertResult.sent;
          }),
        ],
      );
      final result = container.read(snippetsProvider.notifier).insert('s', cancel: cancel);
      if (dispose) {
        container.dispose();
      } else {
        cancel.cancel();
      }
      pending.complete('payload');
      expect(await result, InsertResult.rejected);
      expect(resolved, isNull);
      if (!dispose) container.dispose();
    });
  }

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
          inserted = await text();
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

  test('Snippets.insert propagates resolver failure to the guarded insertion', () async {
    String? inserted;
    final container = ProviderContainer(
      overrides: [
        snippetsProvider.overrideWith(
          () => _MemorySnippets([Snippet(id: 'find', label: 'Find', text: r'find -name "${{clipboard}}"')]),
        ),
        snippetClipboardProvider.overrideWithValue(() async => throw StateError('unavailable')),
        snippetInsertionProvider.overrideWithValue((text, {required run, cancel}) async {
          inserted = await text();
          return InsertResult.sent;
        }),
      ],
    );
    addTearDown(container.dispose);

    expect(container.read(snippetsProvider.notifier).insert('find'), throwsStateError);
    expect(inserted, isNull);
  });
}
