import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/shutdown.dart';
import 'package:sshairy/features/settings/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/diagnostics.dart';
import 'package:sshairy/l10n/app_localizations.dart';
import 'package:sshairy/platform/desktop_window.dart';

Future<T> _awaitWithPumps<T>(WidgetTester tester, Future<T> future) async {
  T? value;
  var done = false;
  Object? error;
  StackTrace? stack;
  future.then(
    (v) {
      value = v;
      done = true;
    },
    onError: (Object e, StackTrace s) {
      error = e;
      stack = s;
      done = true;
    },
  );
  for (var i = 0; i < 200 && !done; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done, isTrue, reason: 'exit request must complete');
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  return value as T;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('sshairy/window-tray-test');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<
    ({
      ProviderContainer container,
      DesktopWindow window,
      List<MethodCall> calls,
      List<AppExitType> exits,
      Directory dir,
    })
  >
  mount(WidgetTester tester, {bool? windows = true, TargetPlatform? platform, bool rejectTray = false}) async {
    final calls = <MethodCall>[];
    final exits = <AppExitType>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'initialize') return {'maximized': false, 'active': true};
      if (call.method == 'hideToTray' && rejectTray) {
        throw PlatformException(code: 'tray_unavailable', message: 'unavailable');
      }
      return null;
    });
    final window = DesktopWindow(
      channel: channel,
      windows: windows,
      platform: platform,
      exitApplication: (type) async {
        exits.add(type);
        return AppExitResponse.exit;
      },
    );
    await window.initialize();
    final dir = Directory.systemTemp.createTempSync('sshairy-shutdown-tray-');
    final container = ProviderContainer(
      overrides: [
        dataDirProvider.overrideWithValue(dir.path),
        diagnosticLogProvider.overrideWithValue(DiagnosticLog.disabled()),
      ],
    );
    await tester.runAsync(() async {
      container.read(settingsProvider);
      await container.read(settingsProvider.notifier).saved;
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _awaitWithPumps(tester, container.read(settingsProvider.notifier).saved);
      container.dispose();
      window.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ShutdownGuard(window: window, child: const Scaffold()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (container: container, window: window, calls: calls, exits: exits, dir: dir);
  }

  test('DesktopWindow hideToTray, beforeExit and releaseSingleInstance work as expected', () async {
    final calls = <MethodCall>[];
    var failTray = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'initialize') return {'maximized': false, 'active': true};
      if (call.method == 'hideToTray' && failTray) throw PlatformException(code: 'tray_unavailable');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final window = DesktopWindow(channel: channel, windows: true);
    addTearDown(window.dispose);
    await window.initialize();

    expect(window.supportsTray, isTrue);
    expect(await window.hideToTray(showLabel: 'Show Sshairy', quitLabel: 'Quit'), isTrue);
    expect(calls.last.method, 'hideToTray');
    expect(calls.last.arguments, {'show': 'Show Sshairy', 'quit': 'Quit'});

    failTray = true;
    expect(await window.hideToTray(showLabel: 'Show Sshairy', quitLabel: 'Quit'), isFalse);

    final mac = DesktopWindow(channel: channel, platform: TargetPlatform.macOS);
    addTearDown(mac.dispose);
    await mac.initialize();
    expect(mac.supportsTray, isFalse);
    expect(await mac.hideToTray(showLabel: 'Show', quitLabel: 'Quit'), isFalse);

    final events = <String>[];
    window.releaseSingleInstance = () async => events.add('release');
    window.beforeExit = (relaunch) async {
      events.add('beforeExit:$relaunch');
      return true;
    };
    await window.relaunchIfRequested();
    expect(events, ['release', 'beforeExit:false']);
  });

  testWidgets('ask dialog cancel does not save remember; minimize to tray remembers only when checked', (tester) async {
    final env = await mount(tester);

    // 1. Check "Don't remind me again" then Cancel -> setting stays ask.
    final first = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    expect(find.text('Close Sshairy?'), findsOneWidget);
    await tester.tap(find.text("Don't remind me again"));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await first, AppExitResponse.cancel);
    expect(env.container.read(settingsProvider).get(SettingKeys.closeAction), CloseAction.ask);
    expect(env.calls.where((c) => c.method == 'hideToTray'), isEmpty);

    // 2. Minimize to tray without checking -> hides to tray, setting stays ask.
    final second = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Minimize to tray'));
    await tester.pumpAndSettle();
    expect(await second, AppExitResponse.cancel);
    expect(env.container.read(settingsProvider).get(SettingKeys.closeAction), CloseAction.ask);
    expect(env.calls.where((c) => c.method == 'hideToTray').length, 1);

    // 3. Check "Don't remind me again" + Minimize to tray -> saves tray, next close hides without a dialog.
    final third = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    await tester.tap(find.text("Don't remind me again"));
    await tester.pump();
    await tester.tap(find.text('Minimize to tray'));
    expect(await _awaitWithPumps(tester, third), AppExitResponse.cancel);
    await tester.pumpAndSettle();
    expect(env.container.read(settingsProvider).get(SettingKeys.closeAction), CloseAction.tray);
    expect(env.calls.where((c) => c.method == 'hideToTray').length, 2);

    // 4. Subsequent close goes straight to tray without opening the dialog.
    final fourth = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    expect(find.text('Close Sshairy?'), findsNothing);
    expect(await fourth, AppExitResponse.cancel);
    expect(env.calls.where((c) => c.method == 'hideToTray').length, 3);
  });

  testWidgets('ask dialog Quit saves quit when checked and exits without a second prompt', (tester) async {
    final env = await mount(tester);

    final decision = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    await tester.tap(find.text("Don't remind me again"));
    await tester.pump();
    await tester.tap(find.text('Quit'));
    expect(await _awaitWithPumps(tester, decision), AppExitResponse.exit);
    await tester.pumpAndSettle();

    expect(env.container.read(settingsProvider).get(SettingKeys.closeAction), CloseAction.quit);
    expect(find.text('Quit Sshairy?'), findsNothing);
  });

  testWidgets('trayQuit restores the window and bypasses CloseAction.tray to run normal quit confirmation', (
    tester,
  ) async {
    final env = await mount(tester);
    await tester.runAsync(() => env.container.read(settingsProvider.notifier).set(SettingKeys.closeAction, CloseAction.tray));

    final quitting = env.window.quit();
    await tester.pumpAndSettle();
    expect(env.calls.any((c) => c.method == 'show'), isTrue);
    expect(find.text('Quit Sshairy?'), findsOneWidget);
    expect(find.text('Close Sshairy?'), findsNothing);

    // Cancelling the quit confirmation keeps the app running.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await quitting, AppExitResponse.cancel);
    expect(env.exits, isEmpty);

    // Confirming quits via AppExitType.required.
    final quittingAgain = env.window.quit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Quit'));
    expect(await _awaitWithPumps(tester, quittingAgain), AppExitResponse.exit);
    await tester.pumpAndSettle();
    expect(env.exits, [AppExitType.required]);
  });

  testWidgets('restart bypasses CloseAction.tray and triggers beforeExit(true) + releaseSingleInstance', (tester) async {
    final env = await mount(tester);
    await tester.runAsync(() async {
      await env.container.read(settingsProvider.notifier).set(SettingKeys.closeAction, CloseAction.tray);
      await env.container.read(settingsProvider.notifier).set(SettingKeys.confirmQuit, false);
    });

    final events = <String>[];
    env.window.releaseSingleInstance = () async => events.add('release');
    env.window.beforeExit = (relaunch) async {
      events.add('beforeExit:$relaunch');
      return true;
    };

    await _awaitWithPumps(tester, env.window.restart());
    expect(events, ['release', 'beforeExit:true']);
    expect(env.calls.where((c) => c.method == 'hideToTray'), isEmpty);
    final allowIndex = env.calls.indexWhere((c) => c.method == 'allowForeground' && c.arguments == null);
    final hideIndex = env.calls.indexWhere((c) => c.method == 'hide');
    expect(allowIndex, isNonNegative);
    expect(hideIndex, greaterThan(allowIndex));
    expect(env.exits, [AppExitType.required]);
  });

  testWidgets('plain quit does not release foreground lock before hide', (tester) async {
    final env = await mount(tester);
    await tester.runAsync(() => env.container.read(settingsProvider.notifier).set(SettingKeys.confirmQuit, false));

    await _awaitWithPumps(tester, env.window.quit());
    expect(env.calls.where((c) => c.method == 'allowForeground'), isEmpty);
    expect(env.calls.where((c) => c.method == 'hide'), isNotEmpty);
    expect(env.exits, [AppExitType.required]);
  });

  testWidgets('non-Windows platforms ignore CloseAction and run normal quit flow', (tester) async {
    final env = await mount(tester, windows: null, platform: TargetPlatform.macOS);
    await tester.runAsync(() => env.container.read(settingsProvider.notifier).set(SettingKeys.closeAction, CloseAction.tray));

    final decision = WidgetsBinding.instance.handleRequestAppExit();
    await tester.pumpAndSettle();
    expect(find.text('Quit Sshairy?'), findsOneWidget);
    expect(find.text('Close Sshairy?'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await decision, AppExitResponse.cancel);
    expect(env.calls.where((c) => c.method == 'hideToTray'), isEmpty);
  });
}
