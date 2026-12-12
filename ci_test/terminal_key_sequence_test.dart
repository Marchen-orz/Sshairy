import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/terminal/adapters/zmodem_files.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/features/snippets/api.dart';
import 'package:sshairy/features/workspace/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _Channel implements ShellChannel {
  final _stdout = StreamController<Uint8List>.broadcast();
  final _done = Completer<void>();
  final writes = <List<int>>[];
  void emit(List<int> bytes) => _stdout.add(Uint8List.fromList(bytes));

  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => _done.future;
  @override
  void write(Uint8List data) => writes.add(List.of(data));
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_stdout.close());
  }
}

class _Files implements ZModemFiles {
  @override
  Future<String?> saveLocation(String suggestedName) async => null;
  @override
  Future<List<ZModemUpload>> pickUploads() async => const [];
}

void main() {
  group('decodeKeySequence', () {
    test('decodes tmux prefixes, return keys and WindTerm-compatible escapes', () {
      expect(decodeKeySequence(r'\x02p'), [0x02, 0x70]);
      expect(decodeKeySequence(r'ls\r'), [0x6c, 0x73, 0x0d]);
      expect(decodeKeySequence(r'\n\t\e\\'), [0x0a, 0x09, 0x1b, 0x5c]);
      expect(decodeKeySequence(r'\x03\xFF'), [0x03, 0xff]);
      expect(decodeKeySequence(r'\m-x'), [0x1b, 0x78]);
    });

    test('decodes the remaining control, Unicode and octal escapes to exact bytes', () {
      expect(decodeKeySequence(r'\a\b\f\v\0\010\377'), [0x07, 0x08, 0x0c, 0x0b, 0x00, 0x08, 0xff]);
      expect(decodeKeySequence(r'\c-A\c-?'), [0x01, 0x7f]);
      expect(decodeKeySequence(r'\u0024\u5DE6\uD83D\uDE80'), utf8.encode(r'$左🚀'));
      expect(() => decodeKeySequence(r'\uD800'), throwsA(isA<KeySequenceFormatException>()));
    });

    test('encodes recorded bytes as readable escapes that decode back unchanged', () {
      expect(encodeKeySequence([0x02, 0x6e]), r'\x02n');
      expect(encodeKeySequence([0x1b, 0x5b, 0x41, 0x0d, 0x09, 0x5c, 0x7f]), r'\e[A\r\t\\\x7F');
      for (final bytes in [
        [0x02, 0x6e],
        utf8.encode('左 \\ 🚀'),
        [0xff, 0xc3, 0x28, 0xe4, 0xb8],
        [0x00, 0x30, 0x1b, 0x37],
      ]) {
        expect(decodeKeySequence(encodeKeySequence(bytes)), bytes);
      }
    });

    test('encodes literal Unicode and real line endings without treating them as commands', () {
      expect(decodeKeySequence('左\r\n右'), utf8.encode('左\r\n右'));
      expect(decodeKeySequence(r'\\n'), [0x5c, 0x6e]);
    });

    test('rejects malformed, incomplete, oversized and empty sequences before sending', () {
      expect(() => decodeKeySequence(''), throwsA(isA<KeySequenceFormatException>()));
      expect(() => decodeKeySequence(r'末尾\'), throwsA(isA<KeySequenceFormatException>()));
      expect(() => decodeKeySequence(r'\x0G'), throwsA(isA<KeySequenceFormatException>()));
      expect(() => decodeKeySequence(r'\777'), throwsA(isA<KeySequenceFormatException>()));
      expect(() => decodeKeySequence(r'\unknown'), throwsA(isA<KeySequenceFormatException>()));
      expect(() => decodeKeySequence('a' * 65537), throwsA(isA<KeySequenceFormatException>()));
    });
  });

  testWidgets('wrapped readline redraw before the first line feed preserves only the command output', (tester) async {
    final channel = _Channel();
    final session = TerminalSession.remote(
      const SessionId('wrapped-input'),
      const LinkTerminalTarget(
        peerId: 'peer',
        peerName: 'Peer',
        remoteId: 'remote',
        title: 'Shell',
        targetLabel: 'Shell',
        kind: LinkTerminalKind.mirror,
      ),
      (_, _) async => channel,
    );
    addTearDown(session.dispose);
    unawaited(session.connect());
    await tester.pump();
    Future<void> feed(String text) async {
      channel.emit(utf8.encode(text));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
    }

    const prompt = 'u@box:~\$ ';
    final padding = 'x' * session.cols;
    final command = 'printf $padding';
    await feed('$prompt$command');
    expect(session.readAiContext().draft, command);
    session.commandSubmitted();
    await feed('\x1b[A\r\x1b[K');
    await feed('$prompt$command\r\nfirst\r\nsecond\r\n$prompt');
    final result = session.readAiHistory(session.readAiContext()).single;
    expect(result.resultStatus, TerminalAiHistoryResultStatus.available);
    expect(result.output.trim(), 'first\nsecond');
    expect(result.exitCode, isNull);

    await feed(command);
    session.commandSubmitted();
    await feed('\x1b[A\x1b[B\r\nvalue\x1b[A\x1b[B\r\n$prompt');
    final changed = session.readAiHistory(session.readAiContext()).last;
    expect(changed.resultStatus, TerminalAiHistoryResultStatus.unavailable);
    expect(changed.output, isEmpty);

    await feed(command);
    session.commandSubmitted();
    await feed('\x1b[?1049hprivate\x1b[?1049l\r\nvalue\r\n$prompt');
    final switched = session.readAiHistory(session.readAiContext()).last;
    expect(switched.resultStatus, TerminalAiHistoryResultStatus.unavailable);
    expect(switched.output, isEmpty);

    const semantic = '\x1b]133;A\x07$prompt\x1b]133;B\x07';
    await feed('\r\n$semantic$command');
    session.commandSubmitted();
    await feed('\x1b[A\x1b[B\x1b]133;C\x07\r\nvalue\r\n\x1b]133;D;7\x07$semantic');
    final marked = session.readAiHistory(session.readAiContext()).last;
    expect(marked.output.trim(), 'value');
    expect(marked.exitCode, 7);
  });

  test('raw sequence writes exact bytes once, without paste framing or added return', () async {
    final channel = _Channel();
    final session = TerminalSession.remote(
      const SessionId('quick-bar-sequence'),
      const LinkTerminalTarget(
        peerId: 'peer',
        peerName: 'Peer',
        remoteId: 'remote',
        title: 'Shell',
        targetLabel: 'Shell',
        kind: LinkTerminalKind.mirror,
      ),
      (_, _) async => channel,
    );
    addTearDown(session.dispose);
    final connecting = session.connect();
    for (var i = 0; i < 100 && session.status != SessionStatus.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(session.status, SessionStatus.connected);
    expect(session.sendKeySequence([0x02, 0x6e]), InsertResult.sent);
    expect(channel.writes, [
      [0x02, 0x6e],
    ]);
    expect(session.sendKeySequence([0x6c, 0x73, 0x0d]), InsertResult.sent);
    expect(channel.writes.last, [0x6c, 0x73, 0x0d]);
    channel.close();
    await connecting;
    expect(session.sendKeySequence([0x02, 0x70]), InsertResult.unavailable);
  });

  test('raw sequence is refused once the shell starts a ZMODEM protocol session', () async {
    final channel = _Channel();
    final session = TerminalSession.remote(
      const SessionId('quick-bar-zmodem'),
      const LinkTerminalTarget(
        peerId: 'peer',
        peerName: 'Peer',
        remoteId: 'remote-z',
        title: 'Transfer',
        targetLabel: 'Transfer',
        kind: LinkTerminalKind.mirror,
      ),
      (_, _) async => channel,
      zmodemFiles: _Files(),
    );
    addTearDown(session.dispose);
    final connecting = session.connect();
    for (var i = 0; i < 100 && session.status != SessionStatus.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    channel.emit([0x2a, 0x2a, 0x18, 0x42, 0x30, 0x30]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final writesBeforeAttempt = channel.writes.length;
    expect(session.sendKeySequence([0x02, 0x6e]), InsertResult.unavailable);
    expect(channel.writes.length, writesBeforeAttempt, reason: 'the user macro must not enter the ZMODEM channel');
    channel.close();
    await connecting;
  });

  testWidgets('desktop bar follows connection state and shortcuts only send once from terminal focus', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('quick-bar-workspace-');
    File('${dir.path}/settings.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'importOffered': true,
        'showMonitor': false,
        'showFiles': false,
        'quickBar': {
          'visible': true,
          'pinned': ['next'],
          'shortcuts': {'next': 'Ctrl+Alt+K'},
        },
      }),
    );
    File('${dir.path}/snippets.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'snippets': [
          {'id': 'next', 'label': 'Next window', 'text': r'\x02n', 'tags': [], 'kind': 'keys'},
        ],
      }),
    );
    final container = ProviderContainer(overrides: [...appOverrides(), dataDirProvider.overrideWithValue(dir.path)]);
    final channel = _Channel();
    final opening = Completer<ShellChannel>();
    container
        .read(workspaceProvider.notifier)
        .openRemote(
          const LinkTerminalTarget(
            peerId: 'peer',
            peerName: 'Peer',
            remoteId: 'r1',
            title: 'Shell',
            targetLabel: 'Shell',
            kind: LinkTerminalKind.mirror,
          ),
          (_, _) => opening.future,
        );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      channel.close();
      container.dispose();
      await tester.runAsync(() async {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: WorkspacePage(openPalette: (_) async {}),
        ),
      ),
    );
    await tester.pump();
    final button = find.widgetWithText(TextButton, 'Next window');
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    opening.complete(channel);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    await tester.tap(button);
    await tester.pump();
    expect(channel.writes, [
      [2, 110],
    ]);
    channel.writes.clear();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.pump();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(channel.writes, [
      [2, 110],
    ]);
    channel.writes.clear();
    await tester.tap(find.byKey(const ValueKey('quick-bar-manage')));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(channel.writes, isEmpty);
    expect(find.byType(SnippetsPanel), findsOneWidget, reason: 'managing the bar opens the snippets panel');
    await tester.tap(find.byTooltip('Close pane'));
    await tester.pumpAndSettle();
    channel.close();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
