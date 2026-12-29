import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/features/terminal/domain/insertion.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

Widget _app(Widget Function(BuildContext context) builder) => MaterialApp(
  theme: buildTheme(Brightness.light),
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: Builder(builder: builder)),
);

class _Channel implements ShellChannel {
  final _done = Completer<void>();
  final writes = StringBuffer();
  @override
  Stream<Uint8List> get stdout => const Stream.empty();
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => _done.future;
  @override
  void write(Uint8List bytes) => writes.write(utf8.decode(bytes));
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
  }
}

void main() {
  test('approveInsertion forwards edited text and rejects null', () async {
    String? sent;
    final ok = await approveInsertion(
      preview: const InsertPreview('root@host', 'echo old', run: true),
      confirmMultiline: true,
      current: () => true,
      confirm: (preview) async => '${preview.text} && echo new',
      send: (text) => sent = text,
    );
    expect(ok, InsertResult.sent);
    expect(sent, 'echo old && echo new');

    sent = null;
    final rejected = await approveInsertion(
      preview: const InsertPreview('root@host', 'echo cancel', run: true),
      confirmMultiline: true,
      current: () => true,
      confirm: (_) async => null,
      send: (text) => sent = text,
    );
    expect(rejected, InsertResult.rejected);
    expect(sent, isNull);

    final emptied = await approveInsertion(
      preview: const InsertPreview('root@host', 'echo cancel', run: true),
      confirmMultiline: true,
      current: () => true,
      confirm: (_) async => '',
      send: (text) => sent = text,
    );
    expect(emptied, InsertResult.rejected);
    expect(sent, isNull);
  });

  testWidgets('session sends and remembers the edited text, with Windows line breaks as one Enter', (tester) async {
    final channel = _Channel();
    final session = TerminalSession.remote(
      const SessionId('s'),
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
    unawaited(session.connect());
    await tester.pump();
    expect(session.canInsert, isTrue);

    final previews = <InsertPreview>[];
    expect(
      await session.insert('one\r\ntwo\r\n', confirm: (p) async => (previews..add(p)).last.text),
      InsertResult.sent,
    );
    expect(previews.single.text, 'one\ntwo\n');
    expect(previews.single.editable, isTrue);
    expect(channel.writes.toString(), 'one\rtwo\r');

    channel.writes.clear();
    expect(await session.insert('echo old', run: true, confirm: (_) async => 'echo new'), InsertResult.sent);
    expect(channel.writes.toString(), 'echo new\r');
    expect(session.commandHistory.value, contains('echo new'));
    expect(session.commandHistory.value, isNot(contains('echo old')));

    expect(const InsertPreview('h', 'a\rb', run: false).editable, isFalse);
    session.close();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('clearing disables confirm, pasted control characters are dropped, cancelling returns null', (
    tester,
  ) async {
    final cancel = CancellationToken();
    final results = <String?>[];
    await tester.pumpWidget(
      _app(
        (context) => TextButton(
          onPressed: () async => results.add(
            await confirmTerminalInsert(
              context,
              InsertPreview('root@host', 'echo hi', run: true, cancellation: cancel),
            ),
          ),
          child: const Text('open'),
        ),
      ),
    );
    Future<void> open() async {
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    FilledButton run() => tester.widget(find.widgetWithText(FilledButton, 'Run'));

    await open();
    EditableText editor() => tester.widget(find.byType(EditableText));
    expect(editor().focusNode.hasFocus, isFalse);
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(editor().focusNode.hasFocus, isTrue);
    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(run().onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'a\x03\x1b\u0085\tb\r\nc');
    await tester.pump();
    expect(run().onPressed, isNotNull);
    await tester.tap(find.text('Run'));
    await tester.pumpAndSettle();
    expect(results, ['a\tb\nc']);

    await open();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(results, ['a\tb\nc', null]);

    await open();
    cancel.cancel();
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(results, ['a\tb\nc', null, null]);
  });

  testWidgets('confirmTerminalInsert allows editing plain text and keeps control bytes read-only', (tester) async {
    String? result;
    await tester.pumpWidget(
      _app(
        (context) => Column(
          children: [
            TextButton(
              onPressed: () async {
                result = await confirmTerminalInsert(context, const InsertPreview('root@host', 'echo hi', run: true));
              },
              child: const Text('open plain'),
            ),
            TextButton(
              onPressed: () async {
                result = await confirmTerminalInsert(
                  context,
                  const InsertPreview('root@host', 'echo\x03hi', run: true),
                );
              },
              child: const Text('open ctrl'),
            ),
          ],
        ),
      ),
    );

    await tester.tap(find.text('open plain'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'echo edited');
    await tester.pump();
    await tester.tap(find.text('Run'));
    await tester.pumpAndSettle();
    expect(result, 'echo edited');

    await tester.tap(find.text('open ctrl'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(SelectableText), findsOneWidget);
    await tester.tap(find.text('Run'));
    await tester.pumpAndSettle();
    expect(result, 'echo\x03hi');
  });
}
