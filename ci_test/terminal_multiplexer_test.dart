import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/theme.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/connections/domain/transport.dart';
import 'package:sshairy/features/hosts/api.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/features/terminal/domain/directory.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

const _prompt = 'u@box:~/mux\$ ', _inA = 'u@box:~/mux/a\$ ';

/// What screen 4.09 and tmux 3.4 send when they start in an 80x24 terminal.
const _screenStart =
    '\x1b[?1049h\x1b[22;0;0t\x1b[4l\x1b[?1h\x1b=\x1b[0m\x1b(B\x1b[1;24r\x1b[H\x1b[2J\x1b[H\x1b[2J$_prompt';
const _tmuxStart =
    '\x1b[?1049h\x1b[H\x1b[2J\x1b[1;1H\x1b[1;24r$_prompt\x1b[K\x1b[24;1H\x1b[30m\x1b[42m[0] 0:bash*\x1b[m'
    '\x1b[?25h\x1b[1;14H';

/// `seq 30` from the fourth row: screen lets the terminal scroll, tmux scrolls a region above its status line.
final _screenSeq = '\r\n${[for (var i = 1; i < 10; i++) '$i\x08\n'].join()}${_lines(10, 30)}$_inA';
final _tmuxSeq =
    '\r\n${_lines(1, 12)}\x1b[1;23r\x1b[1;1H\x1b[6S\x1b[10B${_lines(13, 24, '\x1b[K')}\x1b[K\x1b[1;24r'
    '\x1b[23;1H\x1b[1;23r\x1b[1;1H\x1b[6S\x1b[17d${_lines(25, 30, '\x1b[K')}\x1b[K\x1b[1;24r\x1b[23;1H$_inA';

String _lines(int from, int to, [String end = '']) => [for (var i = from; i <= to; i++) '$i$end\r\n'].join();

String _windows(List<String> paths) => 'mux ${paths.length}\nhost box\nhome /home/u\n${paths.join('\n')}\n';

class _Shell implements ShellChannel {
  final output = StreamController<Uint8List>();
  final ended = Completer<void>();
  final writes = <String>[];
  @override
  Stream<Uint8List> get stdout => output.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => ended.future;
  @override
  void write(Uint8List data) => writes.add(utf8.decode(data));
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (ended.isCompleted) return;
    ended.complete();
    unawaited(output.close());
  }
}

/// Answers every lookup with [answer].
class _Transport implements Transport {
  final shell = _Shell();
  final _done = Completer<void>();
  var answer = '', lookups = 0;
  @override
  String? get serverVersion => null;
  @override
  Future<void> get done => _done.future;
  @override
  bool get isClosed => _done.isCompleted;
  @override
  Future<ShellChannel> openShell({
    required int cols,
    required int rows,
    Map<String, String> environment = const {},
  }) async => shell;
  @override
  Future<ExecResult> exec(String command, {int limit = 0, Duration? timeout, CancellationToken? cancel}) async {
    lookups++;
    return ExecResult(Uint8List.fromList(utf8.encode(answer)), Uint8List(0), 0);
  }

  @override
  Future<FileSystem> openFiles() => throw UnimplementedError();
  @override
  Future<Tunnel> connectTo(String host, int port) => throw UnimplementedError();
  @override
  Future<RemoteListener> listen(String host, int port) => throw UnimplementedError();
  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
  }
}

/// The files of a terminal reached through a computer, which looks for its shell.
class _LinkedFiles implements FileSystem, ShellLocator {
  var answer = const ShellLocation([]);
  @override
  Future<ShellLocation> locateShell() async =>
      ShellLocation.fromJson(jsonDecode(jsonEncode(answer)) as Map<String, dynamic>);
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _NoPrompts implements ConnectPrompts {
  @override
  Future<TrustChoice> hostKey(HostKeyPrompt prompt) async => TrustChoice.reject;
  @override
  Future<SecretAnswer?> secret(SecretRequest request) async => null;
}

class _Assets extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(
    utf8.encode(
      key.endsWith('manifest.json')
          ? '{"commands":{"git":"git.json"}}'
          : '{"name":"git","subcommands":[{"name":"status"},{"name":"stash"}]}',
    ),
  );
}

class _Ai implements TerminalAiService {
  final generations = <Completer<TerminalAiGeneration>>[];
  final history = <List<TerminalAiHistoryEntry>>[];
  @override
  void recordCompletionAccepted() {}
  @override
  List<String> cachedCompletions(TerminalAiContext context) => const [];
  @override
  bool canGenerate(TerminalAiContext context) => context.ready;
  @override
  bool canComplete(TerminalAiContext context) => false;
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<String?> complete(
    TerminalAiContext context,
    List<TerminalAiHistoryEntry> history,
    CancellationToken cancel, {
    void Function()? onStarted,
    void Function(Duration)? onDeferred,
  }) async => null;
  @override
  Future<TerminalAiGeneration> generate(
    TerminalAiContext context,
    String instruction,
    CancellationToken cancel, {
    List<TerminalAiHistoryEntry> history = const [],
    List<TerminalAiStep> steps = const [],
    int stepsLeft = 12,
    List<TerminalAiExchange> previous = const [],
    void Function(String message)? onMessage,
  }) {
    this.history.add(history);
    generations.add(Completer());
    return generations.last.future;
  }
}

void main() {
  group('lookup', () {
    late Directory proc;
    setUp(() => proc = Directory.systemTemp.createTempSync('sshairy-mux-'));
    tearDown(() => proc.deleteSync(recursive: true));

    void process(int pid, String name, {required int parent, int tty = 0, int? foreground}) {
      Directory('${proc.path}/$pid/fd').createSync(recursive: true);
      File('${proc.path}/$pid/stat')
          .writeAsStringSync('$pid ($name) S $parent $pid $pid $tty ${foreground ?? pid} 0\n');
      File('${proc.path}/$pid/cwd').writeAsStringSync('/dir/$pid\n');
    }

    // Links are stored as text and the terminal's name as a file, since Windows cannot create symlinks.
    void holdsTerminal(int client, int server) {
      File('${proc.path}/$client/fd/0').writeAsStringSync('pts7\n');
      File('${proc.path}/$server/fd/pts7').createSync();
    }

    Future<ShellLocation> locate() async {
      final command = processDirectoryQuery(100).replaceFirst('cd /proc', r'readlink() { cat "$1"; }; cd .');
      final result = await Process.run('sh', ['-c', command], workingDirectory: proc.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return parseDirectoryQuery(result.stdout as String);
    }

    test('screen: the server holding this terminal gives its windows, and only those at a shell', () async {
      process(100, 'bash', parent: 90, tty: 1, foreground: 110);
      process(110, 'screen', parent: 100, tty: 1);
      process(200, 'screen', parent: 1);
      process(210, 'bash', parent: 200, tty: 2);
      process(300, 'screen', parent: 1);
      process(310, 'bash', parent: 300, tty: 3);
      holdsTerminal(110, 200);
      var found = await locate();
      expect((found.path, found.multiplexed, found.whole), ('/dir/210', true, true));

      process(210, 'bash', parent: 200, tty: 2, foreground: 211);
      process(211, 'vim', parent: 210, tty: 2);
      expect((await locate()).path, isNull);

      process(220, 'bash', parent: 200, tty: 4);
      found = await locate();
      expect(found.path, isNull, reason: 'the window shown is not known');
      final host = Process.runSync('sh', ['-c', 'uname -n']).stdout as String;
      expect(found.at('u@${host.trim()}:/dir/220\$ '), '/dir/220');
      expect(found.at('u@${host.trim()}:/dir/210\$ '), isNull, reason: 'vim runs there');
    });

    test('tmux: its client names the pane; a split or copy mode gives the directory only', () async {
      process(100, 'bash', parent: 90, tty: 1, foreground: 110);
      process(110, 'tmux: client', parent: 100, tty: 1);
      process(200, 'tmux: server', parent: 1);
      process(210, 'bash', parent: 200, tty: 2);
      process(220, 'zsh', parent: 200, tty: 3);
      File('${proc.path}/210/environ').writeAsStringSync('A=1\x00TMUX=/tmp/s,200,0\x00');
      holdsTerminal(110, 200);
      for (final (panes, zoomed, copying, whole) in [
        (1, 0, 0, true),
        (2, 0, 0, false),
        (2, 1, 0, true),
        (1, 0, 1, false),
      ]) {
        final exe = File('${proc.path}/110/exe')
          ..writeAsStringSync('#!/bin/sh\n[ "\$2" = /tmp/s ] && echo "pts7 220 $panes $zoomed $copying"\n');
        if (!Platform.isWindows) Process.runSync('chmod', ['+x', exe.path]);
        final found = await locate();
        expect((found.path, found.whole), ('/dir/220', whole), reason: '$panes $zoomed $copying');
      }
    });
  }, skip: Platform.isWindows && !File(r'C:\Program Files\Git\usr\bin\sh.exe').existsSync());

  test('one screen window must match the prompt', () {
    final found = parseDirectoryQuery(_windows(['/home/u/mux', '/home/u/mux/a', '/srv/a', '/etc', '/etc']));
    expect(found.path, isNull);
    for (final (prompt, path) in [
      (_prompt, '/home/u/mux'),
      ('(venv) $_inA', '/home/u/mux/a'),
      ('[u@box mux]\$ ', '/home/u/mux'),
      ('[u@box a]\$ ', null),
      ('root@box:/etc# ', '/etc'),
      ('u@other:/etc\$ ', null),
      ('u@box:/gone\$ ', null),
      (null, null),
    ]) {
      expect(found.at(prompt), path, reason: '$prompt');
    }
  });

  late _Transport transport;
  late ConnectionManager manager;
  late TerminalSession session;

  Future<void> feed(WidgetTester tester, String text) async {
    transport.shell.output.add(utf8.encode(text));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.pump();
  }

  Future<void> connect(WidgetTester tester, {Future<void> Function()? mount}) async {
    transport = _Transport();
    manager = ConnectionManager((_, _, _) async => transport, park: Duration.zero);
    session = TerminalSession(
      const SessionId('s'),
      const Host(id: HostId('h'), label: 'box', address: 'box', username: 'u'),
      manager,
      autoConnect: false,
      completionSpecs: CompletionSpecs(bundle: _Assets()),
    );
    await mount?.call();
    unawaited(session.connect(_NoPrompts()));
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    session.close();
    manager.closeAll();
    await tester.pump(const Duration(seconds: 2));
  }

  void type(String keys) => session.sendRemoteInput(utf8.encode(keys));

  /// Echoes [command], presses Enter and shows [output], which ends with the next prompt.
  Future<void> run(WidgetTester tester, String command, String output) async {
    await feed(tester, command);
    expect(session.readAiContext().draft, command);
    session.commandSubmitted();
    type('\r');
    expect(session.readAiContext().ready, isFalse);
    await feed(tester, output);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(session.readAiContext().draft, '');
  }

  for (final (name, start, seq, first) in [
    ('screen', _screenStart, _screenSeq, '8'),
    ('tmux', _tmuxStart, _tmuxSeq, '9'),
  ]) {
    testWidgets('$name: directory, completion and results work like in a plain shell', (tester) async {
      await connect(tester);
      void follow() {}
      session.directory.addListener(follow);
      transport.answer = _windows(['/home/u/mux']);
      await feed(tester, start);
      expect(session.directory.value, '/home/u/mux');

      await feed(tester, 'git st');
      expect(session.commandAssistance.value.candidates.map((c) => c.text), contains('git status '));
      await feed(tester, '\x08\x1b[K' * 6);

      await run(tester, 'echo hi', '\r\nhi\r\n$_prompt');
      var last = session.readAiHistory(session.readAiContext()).last;
      expect(
        (last.text, last.output.trimRight(), last.resultStatus),
        ('echo hi', 'hi', TerminalAiHistoryResultStatus.available),
      );

      transport.answer = _windows(['/home/u/mux/a']);
      await run(tester, 'cd a', '\r\n$_inA');
      expect(session.directory.value, '/home/u/mux/a');

      await run(tester, 'seq 30', seq);
      last = session.readAiHistory(session.readAiContext()).last;
      expect(last.text, 'seq 30');
      expect(last.output.split('\n').first, first);
      expect(last.output.trimRight(), endsWith('29\n30'));
      expect(last.resultStatus, TerminalAiHistoryResultStatus.truncated);
      session.directory.removeListener(follow);
      await close(tester);
    });
  }

  for (final kind in LinkTerminalKind.values) {
    testWidgets('linked $kind: works inside screen once the computer confirms the shell', (tester) async {
      final files = _LinkedFiles();
      var allowed = true, opened = 0;
      transport = _Transport();
      manager = ConnectionManager((_, _, _) async => transport, park: Duration.zero);
      session = TerminalSession.remote(
        const SessionId('linked'),
        LinkTerminalTarget(peerId: 'pc', peerName: 'PC', remoteId: 'r', title: 'box', targetLabel: 'box', kind: kind),
        (_, _) async => transport.shell,
        completionSpecs: CompletionSpecs(bundle: _Assets()),
        linkedFiles: () async {
          opened++;
          return allowed ? files : throw const FsError(FsFailure.lost);
        },
      );
      unawaited(session.connect());
      await tester.pump();
      void follow() {}
      session.directory.addListener(follow);

      files.answer = parseDirectoryQuery(_windows(['/home/u/mux', '/home/u/mux/a']));
      await feed(tester, _screenStart);
      expect(session.directory.value, '/home/u/mux');
      await feed(tester, 'git st');
      expect(session.commandAssistance.value.candidates.map((c) => c.text), contains('git status '));
      await feed(tester, '\x08\x1b[K' * 6);
      await run(tester, 'cd a', '\r\n$_inA');
      expect((session.directory.value, session.readAiContext().ready), ('/home/u/mux/a', true));

      // An older computer tells the directory only.
      files.answer = const ShellLocation(['/home/u/mux']);
      type('\r');
      await feed(tester, '\r\n$_prompt');
      await tester.pump(const Duration(milliseconds: 1600));
      expect((session.directory.value, session.readAiContext().ready), ('/home/u/mux', false));

      session.directory.removeListener(follow);
      await tester.pump(const Duration(seconds: 11));
      allowed = false;
      opened = 0;
      type('\r');
      await feed(tester, '\r\n$_prompt');
      await feed(tester, 'git st');
      await tester.pump(const Duration(seconds: 1));
      await feed(tester, 'a');
      expect((session.readAiContext().ready, opened), (false, 1), reason: 'files are not shared with this phone');
      await close(tester);
    });
  }

  testWidgets('a mirror opened over tmux starts in its screen, at its cursor', (tester) async {
    await connect(tester);
    transport.answer = _windows(['/home/u/mux']);
    await feed(tester, 'outside\r\n${_tmuxStart}ls\r\nfile\r\n${_prompt}git');
    final snapshot = session.captureMirrorSnapshot();
    final text = session.readScreen(session.historySession!)!.text;
    final desktop = session, desktopManager = manager, desktopTransport = transport;

    await connect(tester);
    transport.answer = _windows(['/home/u/mux']);
    await feed(tester, utf8.decode(snapshot));
    expect(session.readScreen(session.historySession!)!.text, text);
    expect((session.readAiContext().ready, session.readAiContext().draft), (true, 'git'));
    await feed(tester, ' st');
    expect(session.readAiContext().draft, 'git st');
    await feed(tester, '\x1b[?1049l');
    expect(session.readScreen(session.historySession!)!.text, isNot(contains('git')));
    await close(tester);
    session = desktop;
    manager = desktopManager;
    transport = desktopTransport;
    await close(tester);
  });

  testWidgets('what only looks like a prompt is asked about once and gets nothing', (tester) async {
    await connect(tester);
    // vim outside screen, a split tmux, and a window at another program.
    for (final answer in ['', 'mux split\nhost box\nhome /home/u\n/home/u/mux\n', _windows([])]) {
      transport
        ..answer = answer
        ..lookups = 0;
      await feed(tester, '\x1b[?1049h\x1b[H\x1b[2J${_prompt}git st');
      await tester.pump(const Duration(seconds: 1));
      await feed(tester, 'a');
      expect(session.readAiContext().ready, isFalse, reason: answer);
      expect(session.commandAssistance.value.candidates, isEmpty, reason: answer);
      expect(transport.lookups, 1, reason: answer);
      type('\r');
      await feed(tester, '\x1b[?1049l');
    }
    await close(tester);
  });

  testWidgets('switching windows drops what was known until the new one is confirmed', (tester) async {
    await connect(tester);
    void follow() {}
    session.directory.addListener(follow);
    transport.answer = _windows(['/home/u/mux', '/home/u/mux/a']);
    await feed(tester, _screenStart);
    expect(session.directory.value, '/home/u/mux');
    expect(session.readAiContext().ready, isTrue);

    type('\x01');
    expect((session.directory.value, session.readAiContext().ready), (null, false));
    type('n');
    await feed(tester, '\x1b[H\x1b[2J$_inA');
    await tester.pump(const Duration(milliseconds: 500));
    expect((session.directory.value, session.readAiContext().ready), ('/home/u/mux/a', true));

    // The same prompt text over a window that left the shell.
    type('\x01');
    type('p');
    transport.answer = _windows(['/home/u/mux', '/srv']);
    await feed(tester, '\x1b[H\x1b[2J$_inA');
    await tester.pump(const Duration(milliseconds: 500));
    expect((session.directory.value, session.readAiContext().ready), (null, false));
    session.directory.removeListener(follow);
    await close(tester);
  });

  testWidgets('inline AI floats its notes, writes only commands and reads their results', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-mux-ai-');
    final ai = _Ai();
    final container = ProviderContainer(
      overrides: [dataDirProvider.overrideWithValue(dir.path), terminalAiServiceProvider.overrideWithValue(ai)],
    );
    await connect(
      tester,
      mount: () => tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildTheme(Brightness.light).copyWith(platform: TargetPlatform.windows),
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: TerminalPane(session, active: true)),
          ),
        ),
      ),
    );
    transport.answer = _windows(['/home/u/mux']);
    Future<void> settle() async {
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
    }

    String screen() => session.readScreen(session.historySession!)!.text;
    final note = find.byKey(const ValueKey('terminal-ai-note'));
    Finder says(String text) => find.descendant(of: note, matching: find.text(text));

    await feed(tester, '${_screenStart}show me disk usage');
    await settle();
    await tester.tap(find.byKey(const ValueKey('terminal-ai-toggle')));
    await tester.pump();
    await feed(tester, '\r\x1b[2K$_prompt');
    await settle();
    expect(says('show me disk usage'), findsOneWidget);
    ai.generations.single.complete(
      const TerminalAiGeneration(TerminalAiGenerationKind.command, command: 'df -h', message: 'Check usage'),
    );
    await settle();
    expect(says('Check usage'), findsOneWidget);
    expect(screen().trim(), _prompt.trim(), reason: 'screen owns the terminal');
    expect(transport.shell.writes.last, 'df -h');
    expect(transport.shell.writes, isNot(contains('\r')));

    await feed(tester, 'df -h');
    await settle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(note, findsNothing);
    await feed(tester, '\r\n/dev/sda1 40%\r\n$_prompt');
    await settle();
    expect(ai.history.last.last.output.trimRight(), '/dev/sda1 40%');
    ai.generations.last.complete(
      const TerminalAiGeneration(TerminalAiGenerationKind.done, message: 'Disk is 40% full'),
    );
    await settle();
    expect(says('Disk is 40% full'), findsOneWidget);
    expect(find.byKey(const ValueKey('terminal-ai-stop')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await settle();
    expect(note, findsNothing, reason: 'it leaves with the next input');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await close(tester);
    container.dispose();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      dir.deleteSync(recursive: true);
    });
  });
}
