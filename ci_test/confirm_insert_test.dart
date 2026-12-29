import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/terminal/domain/insertion.dart';
import 'package:sshairy/features/terminal/presentation/confirm_insert.dart';
import 'package:sshairy/l10n/app_localizations.dart';

Widget _app(Widget Function(BuildContext context) builder) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: Builder(builder: builder)),
);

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
                result = await confirmTerminalInsert(context, const InsertPreview('root@host', 'echo\x03hi', run: true));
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
