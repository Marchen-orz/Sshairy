import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/link/api.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _View extends ChangeNotifier implements AgentConversationView {
  _View(this.timeline, {this.approval});
  @override
  final List<AgentTimelineEntry> timeline;
  @override
  bool busy = false;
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
  test('desktop mirror uses the actual idle composer selection and resets approval for a new chat', () async {
    final dir = await Directory.systemTemp.createTemp('sshairy-airy-mirror-');
    final container = ProviderContainer(overrides: [dataDirProvider.overrideWithValue(dir.path), ...appOverrides()]);
    addTearDown(() async {
      container.dispose();
      await dir.delete(recursive: true);
    });
    final config = container.read(aiConfigurationProvider.notifier);
    final profile = ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://example.org/v1', model: 'alpha');
    await config.save(enabled: true, profile: profile);
    final bridge = container.read(linkDesktopBridgeProvider) as LinkAgentControls;
    final chat = container.read(agentConversationsProvider);
    await chat.ready;
    final initial = bridge.agentSnapshot();
    expect(initial.model, 'alpha');
    expect(initial.contextWindow, profile.contextWindow);
    expect(initial.toJson().toString(), isNot(contains(profile.endpoint)));
    final changed = bridge.agentChanged.first;
    bridge.agentSelectMode('review');
    await changed.timeout(const Duration(seconds: 2));
    expect(bridge.agentSnapshot().mode, 'review');
    bridge.agentSelectMode('unknown');
    bridge.agentSelectModel('invalid id');
    expect(container.read(selectedAgentPermissionModeProvider), AgentPermissionMode.review);
    expect(container.read(selectedAgentModelProvider), isNull);
    bridge.agentSelectModel('beta');
    await container.read(settingsProvider.notifier).saved;
    final selected = bridge.agentSnapshot();
    expect(selected.model, 'beta');
    expect(selected.binding, isNot(initial.binding));
    expect(container.read(aiConfigurationProvider).profile!.model, 'alpha');
    expect(chat.newConversation(), isTrue);
    expect(bridge.agentSnapshot().mode, 'confirm');
    expect(bridge.agentBinding, isNot(selected.binding));
    await chat.saved;
    await config.save(enabled: false, profile: profile);
    expect(bridge.agentBinding, isEmpty);
  });

  testWidgets('phone toolbar shows desktop tokens, picks models and keeps approval available while busy', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final view = _View([AgentChatEntry('user', 'hello')]);
    final models = <String>[];
    final modes = <AgentPermissionMode>[];
    var loads = 0;
    Widget panel() => _app(
      RemoteAgentPanel(
        view: view,
        listenable: view,
        enabled: true,
        target: 'prod',
        onSend: (_) {},
        onStop: () {},
        model: 'desktop-model-with-a-long-name',
        loadModels: (_) async {
          loads++;
          return ['other'];
        },
        onModelChanged: models.add,
        mode: AgentPermissionMode.confirm,
        onModeChanged: modes.add,
        contextUsedTokens: 2048,
        contextWindow: 8192,
        contextReported: true,
      ),
    );
    await tester.pumpWidget(panel());
    await tester.pumpAndSettle();
    expect(loads, 0);
    expect(find.text('25%'), findsOneWidget);
    await tester.tap(find.text('25%'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.textContaining('2048 / 8192 tokens'), findsOneWidget);
    final picker = find.descendant(of: find.byKey(const ValueKey('ai-agent-model')), matching: find.byType(TextButton));
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(loads, 1);
    await tester.tap(find.byKey(const ValueKey('ai-model-option-other')));
    await tester.pumpAndSettle();
    expect(models, ['other']);
    view.busy = true;
    await tester.pumpWidget(panel());
    expect(tester.widget<TextButton>(picker).onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('ai-agent-permission')));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.byKey(const ValueKey('ai-agent-permission-observe')));
    await tester.pump(const Duration(milliseconds: 350));
    expect(modes, [AgentPermissionMode.observe]);
    expect(tester.takeException(), isNull);
  });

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
