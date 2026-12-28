import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/connections/adapters/shell_processes.dart';
import 'package:sshairy/features/terminal/domain/directory.dart';

/// A listing seen from an exec whose sshd is 100, with [shells] as `pid: start time`.
String listing(Map<int, int> shells) => [
  '^ 100',
  '^ 90',
  '^ 1',
  '700 1 5', // a console login below init
  '800 790 40', // another connection's shell
  for (final MapEntry(:key, :value) in shells.entries) '$key 100 $value',
].join('\n');

void main() {
  final noShell = Platform.isWindows && !File(r'C:\Program Files\Git\usr\bin\bash.exe').existsSync();

  test('only the shells of this connection count, in the order they started', () {
    expect(parseShellProcesses(listing({300: 70, 200: 90, 250: 70})), [250, 300, 200]);
    expect(parseShellProcesses(listing({})), isEmpty, reason: "init's consoles are not ours");
    expect(parseShellProcesses(''), isNull, reason: 'no /proc');
    expect(parseShellProcesses("'sh' is not recognized\r\n"), isNull);
  });

  group('matching', () {
    late ShellProcesses processes;
    var running = <int, int>{};
    var queries = 0;
    Future<int?> find(Object shell) => processes.find(shell, () async {
      queries++;
      return listing(running);
    });
    setUp(() {
      processes = ShellProcesses();
      running = {};
      queries = 0;
    });

    test('several shells opened before the first lookup pair up in order, and are then remembered', () async {
      processes
        ..opened('a')
        ..opened('b')
        ..opened('c');
      running = {400: 10, 300: 20, 200: 30};
      expect(await find('b'), 300);
      expect(await find('a'), 400);
      expect(await find('c'), 200);
      expect(queries, 1);
    });

    test('a shell opened later never takes a process already matched', () async {
      processes.opened('a');
      running = {200: 10};
      expect(await find('a'), 200);
      processes.opened('b');
      running = {200: 10, 201: 20};
      expect(await find('b'), 201);
      expect(await find('a'), 200);
    });

    test('a closed shell that lingers on the server is not mistaken for the next one', () async {
      processes.opened('a');
      running = {200: 10};
      await find('a');
      processes
        ..closed('a')
        ..opened('b');
      expect(await find('b'), isNull, reason: 'its own process is not listed yet');
      running = {200: 10, 201: 20};
      expect(await find('b'), 201);
      expect(await find('a'), isNull);
    });

    test('unequal counts stay unknown until they agree', () async {
      processes
        ..opened('gone')
        ..closed('gone')
        ..opened('a');
      running = {200: 10, 201: 20};
      expect(await find('a'), isNull, reason: 'the unmatched closed shell still runs');
      running = {201: 20};
      expect(await find('a'), 201);
    });

    test('a shell opened or closed during the query voids it', () async {
      processes
        ..opened('a')
        ..opened('b');
      final output = Completer<String>();
      final found = processes.find('a', () => output.future);
      processes
        ..closed('b')
        ..opened('c');
      output.complete(listing({200: 10, 202: 30}));
      expect(await found, isNull);
      running = {200: 10, 202: 30};
      expect(await find('a'), 200);
      expect(await find('c'), 202);
    });

    test('a reused process id can be matched again', () async {
      processes.opened('a');
      running = {200: 10};
      await find('a');
      processes.closed('a');
      processes.opened('b');
      running = {};
      expect(await find('b'), isNull);
      running = {200: 50};
      expect(await find('b'), 200);
    });
  });

  group('scripts', () {
    late Directory proc;
    setUp(() => proc = Directory.systemTemp.createTempSync('sshairy-proc-'));
    tearDown(() => proc.deleteSync(recursive: true));

    void process(
      int pid,
      String name, {
      required int parent,
      int? session,
      int tty = 0,
      int foreground = -1,
      int start = 1,
    }) {
      final dir = Directory('${proc.path}/$pid')..createSync();
      File('${dir.path}/stat').writeAsStringSync(
        '$pid ($name) S $parent $pid ${session ?? pid} $tty $foreground 4194304 ${'0 ' * 12}$start 1 1\n',
      );
      File('${dir.path}/cwd').writeAsStringSync('/dir/$pid\n');
    }

    test('are read-only and close no quote early', () {
      for (final command in [shellProcessQuery, processDirectoryQuery(42)]) {
        expect(command, startsWith("sh -c '"));
        expect(command, endsWith("'"));
        expect("'".allMatches(command), hasLength(2));
        expect(command, isNot(contains(RegExp(r'\brm\b|(?<!2)>\s*[^&/=]|\bsudo\b|\bkill\b|\btee\b|\bdd\b'))));
      }
      expect(() => processDirectoryQuery(-1), throwsRangeError);
    });

    for (final shell in ['bash', 'dash']) {
      final missing = noShell || Process.runSync(shell, ['-c', 'true']).exitCode != 0;

      test('$shell lists ancestors and the session leaders that have a terminal', () async {
        process(1, 'init', parent: 0);
        process(90, 'sshd', parent: 1);
        process(100, 'sshd: u@pts/0,pts/1', parent: 90, session: 90);
        process(110, 'sh', parent: 100);
        process(200, 'bash', parent: 100, tty: 34816, start: 500);
        process(201, 'odd) S 1 (x', parent: 100, tty: 34817, start: 400);
        process(210, 'vim', parent: 200, session: 200, tty: 34816);
        process(300, 'bash', parent: 299, tty: 34818, start: 300);
        process(310, 'daemon', parent: 1);
        final command = shellProcessQuery.replaceFirst('cd /proc', 'cd .').replaceFirst(r'c=$$', 'c=110');
        final result = await Process.run(shell, ['-c', command], workingDirectory: proc.path);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect((result.stdout as String).trim().split('\n').take(3), ['^ 100', '^ 90', '^ 1']);
        expect(parseShellProcesses(result.stdout as String), [201, 200]);
      }, skip: missing);

      test('$shell reads the directory of the foreground shell only', () async {
        process(210, 'bash', parent: 200, session: 200, tty: 34816);
        process(220, 'python3', parent: 200, session: 200, tty: 34816);
        process(230, 'a) (bash', parent: 200, session: 200, tty: 34816);
        for (final (foreground, expected) in [
          (200, '/dir/200'),
          (210, '/dir/210'),
          (220, null),
          (230, null),
          (999, null),
        ]) {
          process(200, '-bash', parent: 100, tty: 34816, foreground: foreground);
          // cwd is stored as text, since Windows cannot create symlinks.
          final command = processDirectoryQuery(200)
              .replaceFirst('cd /proc/200', r'readlink() { cat "$1"; }; cd ./200');
          final result = await Process.run(shell, ['-c', command], workingDirectory: proc.path);
          expect(result.exitCode, anyOf(0, 1), reason: '${result.stderr}');
          expect(parseDirectoryQuery(result.stdout as String), expected, reason: 'foreground $foreground');
        }
        process(200, 'bash', parent: 100, foreground: 200);
        final command = processDirectoryQuery(200).replaceFirst('cd /proc/200', r'readlink() { cat "$1"; }; cd ./200');
        final result = await Process.run(shell, ['-c', command], workingDirectory: proc.path);
        expect(result.stdout, isEmpty, reason: 'a process without a terminal is not a login shell');
      }, skip: missing);
    }
  });
}
