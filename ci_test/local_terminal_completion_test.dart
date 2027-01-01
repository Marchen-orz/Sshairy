import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/application/configuration.dart';
import 'package:sshairy/features/ai/application/terminal_service.dart';
import 'package:sshairy/features/ai/domain/model.dart';
import 'package:sshairy/features/terminal/adapters/terminal_paths.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/features/terminal/domain/spec_completion.dart';
import 'package:sshairy/features/terminal/domain/terminal_paths.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/ids.dart';

class _FakeModel implements ModelProvider {
  _FakeModel(this.reply);

  final String reply;
  List<ModelCall> calls = const [];
  final requests = <ModelRequest>[];

  @override
  Stream<ModelEvent> stream(ModelRequest request, CancellationToken cancel) async* {
    requests.add(request);
    yield ModelTextDelta(reply);
    yield ModelMessageComplete(ModelMessage(ModelRole.assistant, text: reply, calls: calls));
  }

  @override
  void close() {}
}

class _Pty implements LocalPty, LocalPtyFactory {
  final _output = StreamController<Uint8List>();
  final _exit = Completer<int>();

  Future<void> say(String text) async {
    _output.add(utf8.encode(text));
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  @override
  Future<LocalPty> start(
    LocalShell shell, {
    required int cols,
    required int rows,
    String? directory,
    CancellationToken? cancel,
  }) async => this;
  @override
  Stream<Uint8List> get output => _output.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  void write(Uint8List data) {}
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (!_exit.isCompleted) _exit.complete(0);
    unawaited(_output.close());
  }
}

void main() {
  for (final (name, output, kept) in [
    ('keeps output whose blank lines ConPTY writes as jumps ahead', '\x1b[4;1HUntracked files:\x1b[5;9Ha.txt', true),
    ('keeps a tab as it came', '\r\n\r\nUntracked files:\r\n\ta.txt', true),
    ('drops output after a jump back', '\x1b[4;1HUntracked files:\x1b[2;1Ha.txt', false),
    ('drops output after a jump over text', '\x1b[4;1Hold\x1b[2;1H\x1b[5;1Ha.txt', false),
  ]) {
    test('a local command result $name', () async {
      final pty = _Pty();
      final session = TerminalSession.local(
        const SessionId('local'),
        const LocalShell(kind: LocalShellKind.gitBash, executable: 'bash'),
        pty,
        autoConnect: false,
      );
      unawaited(session.connect(null));
      await pty.say('\$ git status');
      session.commandSubmitted();
      await pty.say('\r\nOn branch master$output\r\n\$ ');
      final entry = session.readAiHistory(session.readAiContext()).single;
      expect(
        entry.output.trimRight(),
        kept ? 'On branch master\n\nUntracked files:\n${output.contains('\t') ? '\t' : '        '}a.txt' : isEmpty,
      );
      session.close();
    });
  }

  final key = 'synthetic' * 12;
  for (final (name, output, shown) in [
    (
      'keeps text that only mentions tokens and API keys',
      [
        '  --autocompact <auto|tokens>  Auto-compact window size (at least 100k tokens)\r\n',
        '  strictly ANTHROPIC_API_KEY or\r\n  apiKeyHelper via --settings (OAuth and',
      ],
      '  --autocompact <auto|tokens>  Auto-compact window size (at least 100k tokens)\n'
          '  strictly ANTHROPIC_API_KEY or\n  apiKeyHelper via --settings (OAuth and',
    ),
    (
      'hides only a value that arrives in pieces',
      ['host=web\r\napi_', 'key=synth', 'etic-1\r\nport=80'],
      'host=web\napi_key=[REDACTED]\nport=80',
    ),
    ('hides a value that wraps over rows', ['API_KEY=$key\r\nport=80'], 'API_KEY=[REDACTED]\nport=80'),
    (
      'hides a private key',
      ['-----BEGIN PRIVATE KEY-----\r\nAAAA\r\nBBBB\r\n-----END PRIVATE KEY-----\r\nend'],
      '-----BEGIN PRIVATE KEY-----\n[REDACTED]\n-----END PRIVATE KEY-----\nend',
    ),
    (
      'hides a private key whose start is missing',
      ['AAAA\r\nBBBB\r\n-----END PRIVATE KEY-----\r\nend'],
      '[REDACTED]\n-----END PRIVATE KEY-----\nend',
    ),
  ]) {
    test('a command result $name', () async {
      final pty = _Pty();
      final session = TerminalSession.local(
        const SessionId('local'),
        const LocalShell(kind: LocalShellKind.gitBash, executable: 'bash'),
        pty,
        autoConnect: false,
      );
      unawaited(session.connect(null));
      await pty.say('\$ cat file');
      session.commandSubmitted();
      await pty.say('\r\n');
      for (final part in output) {
        await pty.say(part);
      }
      await pty.say('\r\n\$ ');
      expect(session.readAiHistory(session.readAiContext()).single.output.trimRight(), shown);
      session.close();
    });
  }

  group('local shell prompt and working directory recognition', () {
    test('extracts command draft and directory for PowerShell, CMD, Git Bash and Unix shells', () {
      expect(visibleLocalShellCommand(r'PS C:\Users\Dev\repo> git st', '', powershell: true, bash: false), 'git st');
      expect(
        visiblePromptDirectory(r'PS C:\Users\Dev\repo> git st', localKind: LocalShellKind.powershell),
        r'C:\Users\Dev\repo',
      );
      expect(visibleLocalShellCommand('PS /Users/dev/repo> ls -la', '', powershell: true, bash: false), 'ls -la');
      expect(visiblePromptDirectory('PS /Users/dev/repo> ls -la', localKind: LocalShellKind.pwsh), '/Users/dev/repo');
      expect(visibleLocalShellCommand(r'D:\work\proj>dir .\src', '', powershell: false, bash: false), r'dir .\src');
      expect(visiblePromptDirectory(r'D:\work\proj>dir .\src', localKind: LocalShellKind.cmd), r'D:\work\proj');
      expect(visibleLocalShellCommand(r'$ git status', '', powershell: false, bash: true), 'git status');
      expect(
        visiblePromptDirectory(
          r'$ git status',
          localKind: LocalShellKind.gitBash,
          previousLine: 'dev@PC MINGW64 /d/work/repo (main)',
        ),
        '/d/work/repo',
      );
      expect(visibleUnixShellCommand('dev@box ~/proj% git diff', '', percent: true), 'git diff');
      expect(visiblePromptDirectory('dev@box ~/proj% git diff', localKind: LocalShellKind.zsh), '~/proj');
    });
  });

  group('Windows command and spec completion', () {
    final gitSpec = CompletionSpec.fromJson(
      jsonDecode(r'''
{
  "name": "git",
  "subcommands": [
    {
      "name": "checkout",
      "options": [{"name": "-b", "args": {"name": "branch"}}],
      "args": {"name": "branch", "isOptional": true, "suggestions": ["main", "develop"]}
    },
    {
      "name": "add",
      "options": [{"name": ["-A", "--all"]}],
      "args": {"name": "pathspec", "isVariadic": true, "template": "filepaths"}
    }
  ]
}''') as Map<String, Object?>,
    );

    test('PowerShell and CMD syntax preserve backslashes and normalize .exe command names', () {
      final psCtx = CompletionContext.parse(r'git.exe add .\src\ma', syntax: CompletionSyntax.powershell);
      expect(psCtx.supported, isTrue);
      expect(psCtx.words.first.value, 'git.exe');
      expect(psCtx.current.value, r'.\src\ma');

      final subResult = completeSpec(gitSpec, 'git.exe che', syntax: CompletionSyntax.powershell);
      expect(subResult.suggestions.map((s) => s.value), contains('checkout'));

      final pathResult = completeSpec(gitSpec, r'git add .\src\ma', syntax: CompletionSyntax.powershell);
      expect(pathResult.path, isNotNull);
      expect(pathResult.path!.typedPrefix, r'.\src\ma');
      expect(pathResult.path!.syntax, CompletionSyntax.powershell);

      final cmdResult = completeSpec(null, r'type .\doc', syntax: CompletionSyntax.cmd);
      expect(cmdResult.path, isNotNull);
      expect(cmdResult.path!.typedPrefix, r'.\doc');
      expect(cmdResult.path!.syntax, CompletionSyntax.cmd);
    });
  });

  group('local filesystem path completion', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('sshairy-local-paths-');
      Directory('${temp.path}${Platform.pathSeparator}alpha dir').createSync();
      Directory('${temp.path}${Platform.pathSeparator}assets').createSync();
      File('${temp.path}${Platform.pathSeparator}app.dart').writeAsStringSync('void main() {}');
      File('${temp.path}${Platform.pathSeparator}README.md').writeAsStringSync('# hi');
    });

    tearDown(() => temp.deleteSync(recursive: true));

    test(
      'browses local Windows directories, filters folders, and preserves case-insensitive prefix matching',
      () async {
        final reader = LocalDirectoryReader(windows: true, msys: false);
        final browser = RemotePathBrowser(reader, generation: 1, style: PathStyle.windows);
        addTearDown(browser.dispose);

        final dirPath = temp.path.replaceAll('/', r'\');
        final all = await browser.browse(RemotePathQuery(directory: dirPath, prefix: 'a'));
        expect(all.entries.map((e) => e.name), ['alpha dir', 'assets', 'app.dart']);

        final foldersOnly = await browser.browse(RemotePathQuery(directory: dirPath, prefix: 'A', foldersOnly: true));
        expect(foldersOnly.entries.map((e) => e.name), ['alpha dir', 'assets']);

        final absolute = RemotePaths.absolute(r'.\alpha', cwd: dirPath, style: PathStyle.windows);
        expect(absolute, '$dirPath\\alpha');
      },
      // The temp directory is a real drive path only on Windows.
      skip: !Platform.isWindows,
    );

    test('converts MSYS paths for Git Bash local terminals', () {
      expect(LocalDirectoryReader.toMsysPath(r'D:\OneDrive\Projects'), '/d/OneDrive/Projects');
      expect(LocalDirectoryReader.fromMsysPath('/d/OneDrive/Projects'), r'D:\OneDrive\Projects');
      expect(LocalDirectoryReader.fromMsysPath('/c'), r'C:\');
    });
  });

  group('local terminal AI completion and generation', () {
    AiConfiguration enabledConfig() => AiConfiguration(
      enabled: true,
      inlineEnabled: true,
      completionEnabled: true,
      profile: ModelProfile(
        protocol: ModelProtocol.openai,
        endpoint: 'https://api.example.com/v1',
        model: 'gpt-4o-mini',
      ),
    );

    test('inline conversation keeps requests, assistant turns and terminal feedback in order', () async {
      final model = _FakeModel('HTTP 403');
      final service = AiTerminalService(model: model, configuration: enabledConfig, hosts: () => const []);
      addTearDown(service.dispose);
      const context = TerminalAiContext(
        sessionId: SessionId('retry'),
        target: LocalTerminalAiTarget(LocalShellKind.powershell),
        generation: 1,
        revision: 1,
        prompt: TerminalAiPrompt.recognized,
        draft: '',
      );
      const previous = [TerminalAiExchange(request: '测速', reply: 'IPv6 连接失败', generation: 1)];
      final at = DateTime.now();
      const command = 'curl -4 example.com';
      model.calls = [
        ModelCall('call_1', 'suggest_command', {'command': command}),
      ];
      final first = await service.generate(context, '重试', CancellationToken(), previous: previous);
      expect(first.command, command);
      expect(model.requests.single.tools.single.name, 'suggest_command');
      model.calls = const [];
      final steps = [(command: command, message: '切换 IPv4', submittedAt: at, callId: first.callId)];
      final result = await service.generate(
        context,
        '重试',
        CancellationToken(),
        steps: steps,
        history: [
          TerminalAiHistoryEntry(
            text: command,
            at: at,
            generation: 1,
            output: 'http_code=403',
            resultStatus: TerminalAiHistoryResultStatus.available,
            boundary: TerminalAiHistoryBoundary.prompt,
          ),
        ],
        previous: previous,
        stepsLeft: 0,
      );
      expect(result.message, 'HTTP 403');
      final request = model.requests.last;
      final messages = request.messages;
      expect(messages.map((m) => m.role), [
        ModelRole.user,
        ModelRole.assistant,
        ModelRole.user,
        ModelRole.assistant,
        ModelRole.tool,
      ]);
      expect(messages.first.text, contains('测速'));
      expect(messages[1].text, contains('IPv6 连接失败'));
      expect(messages[2].text, contains('重试'));
      expect(messages[2].text, isNot(contains('http_code')));
      expect(messages[3].calls.single.arguments['command'], command);
      expect(messages.last.toolCallId, 'call_1');
      expect(messages.last.toolCallId, messages[3].calls.single.id);
      expect(messages[3].text, contains('切换 IPv4'));
      expect(messages.last.text, contains('terminalResult'));
      expect(messages.last.text, contains('http_code=403'));
      expect(messages.last.text, isNot(contains('instruction')));
      expect(request.system, isNot(contains('"status":"command"')));
      expect(request.tools, isEmpty);
    });

    test('a step whose command the privacy filter hides is reported as withheld, a lost one as unavailable', () async {
      const context = TerminalAiContext(
        sessionId: SessionId('withheld'),
        target: LocalTerminalAiTarget(LocalShellKind.gitBash),
        generation: 1,
        revision: 1,
        prompt: TerminalAiPrompt.recognized,
        draft: '',
      );
      final model = _FakeModel('ok');
      final service = AiTerminalService(model: model, configuration: enabledConfig, hosts: () => const []);
      addTearDown(service.dispose);
      await service.generate(
        context,
        'look',
        CancellationToken(),
        steps: [
          (command: 'cat token.txt', message: '', submittedAt: null, callId: 'a'),
          (command: 'cat notes.txt', message: '', submittedAt: null, callId: 'b'),
        ],
      );
      final results = [
        for (final message in model.requests.single.messages)
          if (message.role == ModelRole.tool) jsonDecode(message.text)['terminalResult']['result']['status'],
      ];
      expect(results, ['withheld', 'unavailable']);
      expect(model.requests.single.messages.map((m) => m.text).join(), isNot(contains('token.txt')));
    });

    test('inline compatibility is opt-in and a rejected call never triggers a fallback', () async {
      const context = TerminalAiContext(
        sessionId: SessionId('compat'),
        target: LocalTerminalAiTarget(LocalShellKind.powershell),
        generation: 1,
        revision: 1,
        prompt: TerminalAiPrompt.recognized,
        draft: '',
      );
      final model = _FakeModel('{"status":"command","command":"pwd"}');
      var compatibility = false;
      final service = AiTerminalService(
        model: model,
        configuration: enabledConfig,
        compatibility: () => compatibility,
        hosts: () => const [],
      );
      addTearDown(service.dispose);
      model.calls = [ModelCall('call_1', 'other_tool', {})];
      await expectLater(service.generate(context, 'where', CancellationToken()), throwsA(isA<TerminalAiFailure>()));
      expect(model.requests.single.tools.single.name, 'suggest_command');
      model.calls = const [];
      compatibility = true;
      final suggestion = await service.generate(context, 'where', CancellationToken());
      expect(suggestion.command, 'pwd');
      expect(model.requests.last.tools, isEmpty);
      expect(model.requests.last.profile.tools, isFalse);
    });

    test('allows local PowerShell/CMD targets, accepts Windows drafts, and requests grounded completions', () async {
      final model = _FakeModel(r'{"status":"suggest","command":"Get-ChildItem -Path .\\src -Recurse"}');
      final service = AiTerminalService(model: model, configuration: enabledConfig, hosts: () => const []);
      addTearDown(service.dispose);

      const psContext = TerminalAiContext(
        sessionId: SessionId('local-ps'),
        target: LocalTerminalAiTarget(LocalShellKind.powershell),
        generation: 1,
        revision: 1,
        prompt: TerminalAiPrompt.recognized,
        draft: r'Get-ChildItem -Path .\s',
        directory: r'D:\work\repo',
      );
      expect(service.canGenerate(psContext), isTrue);
      expect(service.canComplete(psContext), isTrue);

      const cmdContext = TerminalAiContext(
        sessionId: SessionId('local-cmd'),
        target: LocalTerminalAiTarget(LocalShellKind.cmd),
        generation: 1,
        revision: 1,
        prompt: TerminalAiPrompt.recognized,
        draft: r'dir .\src',
        directory: r'D:\work\repo',
      );
      expect(service.canComplete(cmdContext), isTrue);

      final completion = await service.complete(psContext, [
        TerminalAiHistoryEntry(
          text: r'Get-ChildItem -Path .\src -Recurse',
          at: DateTime.utc(2026, 11, 24),
          generation: 1,
          resultStatus: TerminalAiHistoryResultStatus.available,
          boundary: TerminalAiHistoryBoundary.prompt,
        ),
      ], CancellationToken());
      expect(completion, r'Get-ChildItem -Path .\src -Recurse');
      expect(model.requests, hasLength(1));
      expect(model.requests.single.messages.single.text, contains('powershell'));
    });
  });
}
