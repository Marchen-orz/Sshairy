import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/capabilities/api.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/result.dart';

const _cmd = LocalShell(kind: LocalShellKind.cmd, executable: r'C:\Windows\System32\cmd.exe');

class _Pty implements LocalPty {
  final bytes = StreamController<Uint8List>();
  final ended = Completer<int>();
  @override
  Stream<Uint8List> get output => bytes.stream;
  @override
  Future<int> get exitCode => ended.future;
  @override
  void write(Uint8List data) {}
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (ended.isCompleted) return;
    bytes.close();
    ended.complete(0);
  }
}

class _Factory implements LocalPtyFactory {
  _Factory(this.fail);
  final bool fail;
  @override
  Future<LocalPty> start(
    LocalShell shell, {
    required int cols,
    required int rows,
    String? directory,
    CancellationToken? cancel,
  }) async {
    if (fail) throw const ProcessException('cmd.exe', []);
    return _Pty();
  }
}

class _Allow implements AgentAuthority {
  @override
  Future<Result<void>> authorize(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      const Ok(null);
  @override
  Future<Result<void>> revalidate(Capability capability, Map<String, Object?> args, RequestContext context) async =>
      const Ok(null);
}

void main() {
  Future<Map<Object?, Object?>> open({required bool fail}) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-session-state-');
    final container = ProviderContainer(
      overrides: [
        dataDirProvider.overrideWithValue(dir.path),
        ...appOverrides(),
        localShellsProvider.overrideWithValue(const [_cmd]),
        localPtyProvider.overrideWithValue(_Factory(fail)),
      ],
    );
    addTearDown(() async {
      await container.read(terminalSessionsProvider.notifier).shutdown();
      container.dispose();
      // A save the workspace queued may still hold the folder for a moment on Windows.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Left in the temp folder.
      }
    });
    final pending = container.read(capabilityDispatcherProvider).dispatch('session.open', {
      'hostId': 'local',
    }, RequestContext(Origin.agent, authority: _Allow()));
    await pumpEventQueue();
    // The pane starts the shell once it is laid out; here the test does that part.
    unawaited(container.read(terminalSessionsProvider).values.single.connect());
    return ((await pending) as Ok).value as Map;
  }

  test('an agent learns whether the session it opened actually connected', () async {
    expect((await open(fail: false))['state'], 'connected');
    final failed = await open(fail: true);
    expect(failed['state'], 'failed');
    expect(failed['tabId'], isA<String>());
  });
}
