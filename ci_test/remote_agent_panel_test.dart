import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _View extends ChangeNotifier implements AgentConversationView {
  _View(this.timeline, {this.busy = false, this.approval});
  @override
  final List<AgentTimelineEntry> timeline;
  @override
  bool busy;
  @override
  bool reviewing = false;
  @override
  AgentApproval? approval;
  @override
  int? pausedAfter;
  final decisions = <bool>[];

  @override
  void approve(bool allowed, {required AgentApproval expected, bool remember = false}) => decisions.add(allowed);

  @override
  void resume() {}
}

Widget _app(Widget child) => ProviderScope(
  child: MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  ),
);

void main() {
  testWidgets('a mirrored desktop Agent uses the same conversation cards and sends from the composer', (tester) async {
    final run = AgentExecution('e1', 'agent.execute', 'prod-web', 'df -h', '')
      ..purpose = 'Check disk usage'
      ..state = 'completed';
    final view = _View([
      AgentChatEntry('user', 'check disk'),
      run,
      AgentChatEntry('assistant', 'Disk is fine.'),
    ], approval: AgentApproval('prod-web', 'systemctl reload nginx', '/', 'agent.execute', purpose: 'Reload nginx'));
    final sent = <String>[];
    await tester.pumpWidget(
      _app(
        RemoteAgentPanel(
          view: view,
          listenable: view,
          enabled: true,
          target: 'prod-web',
          onSend: sent.add,
          onStop: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('check disk'), findsOneWidget);
    expect(find.text('Disk is fine.'), findsOneWidget);
    expect(find.text('Check disk usage'), findsWidgets);
    expect(find.text('systemctl reload nginx'), findsWidgets);
    expect(find.text('prod-web'), findsWidgets);

    await tester.enterText(find.byType(TextField), 'check memory');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    expect(sent, ['check memory']);
  });
}
