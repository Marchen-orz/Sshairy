import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/design/dock_panel.dart';
import 'package:sshairy/features/ai/api.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _Pty implements LocalPtyFactory, LocalPty {
  final started = Completer<LocalPty>();
  final _exit = Completer<int>();
  final writes = <int>[];

  @override
  Future<LocalPty> start(
    LocalShell shell, {
    required int cols,
    required int rows,
    String? directory,
    CancellationToken? cancel,
  }) => started.future;
  @override
  Stream<Uint8List> get output => const Stream.empty();
  @override
  Future<int> get exitCode => _exit.future;
  @override
  void resize(int cols, int rows) {}
  @override
  void write(Uint8List data) => writes.addAll(data);
  @override
  void close() {
    if (!_exit.isCompleted) _exit.complete(0);
  }
}

void main() {
  for (final lateConnect in [true, false]) {
    final event = lateConnect ? 'connects' : 'notifies again';
    testWidgets('Airy keeps the caret when the neighboring terminal $event', (tester) async {
      final dir = Directory.systemTemp.createTempSync('sshairy-airy-focus-');
      final profile = ModelProfile(protocol: ModelProtocol.openai, endpoint: 'https://example.invalid', model: 'demo');
      final scope = ProviderContainer(
        overrides: [
          ...appOverrides(),
          dataDirProvider.overrideWithValue(dir.path),
          aiConfigurationProvider.overrideWithBuild((_, _) => AiConfiguration(enabled: true, profile: profile)),
        ],
      );
      final pty = _Pty();
      const shell = LocalShell(kind: LocalShellKind.zsh, executable: '/bin/zsh');
      final session = TerminalSession.local(const SessionId('focus'), shell, pty);
      await tester.binding.setSurfaceSize(const Size(1100, 680));
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        session.close();
        scope.dispose();
        dir.deleteSync(recursive: true);
      });
      await tester.runAsync(() => scope.read(agentConversationsProvider).ready);
      if (!lateConnect) pty.started.complete(pty);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: scope,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: DockPanel(
                open: true,
                onClose: () {},
                closeLabel: 'Close',
                resizeLabel: 'Resize',
                showHeader: false,
                panel: const AgentPanel(),
                child: TerminalPane(session, active: true),
              ),
            ),
          ),
        ),
      );
      await tester.pump(Duration.zero);
      expect(session.status, lateConnect ? SessionStatus.connecting : SessionStatus.connected);

      final goal = find.byKey(const ValueKey('ai-agent-goal'));
      await tester.enterText(goal, 'one two');
      await tester.pump();
      final controller = tester.widget<TextField>(goal).controller!;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      expect(controller.selection.extentOffset, 6);

      if (lateConnect) {
        pty.started.complete(pty);
      } else {
        // Notify listeners without changing the connection state.
        session.stopReconnect();
      }
      await tester.pump(Duration.zero);
      expect(session.status, SessionStatus.connected);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(pty.writes, isEmpty);
      expect(controller.selection.extentOffset, 5);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }
}
