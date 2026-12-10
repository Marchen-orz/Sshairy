import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../foundation/cancellation.dart';

/// Runs one local command in an isolated child process (never touching any visible terminal PTY).
abstract interface class LocalCommandExecutor {
  Future<int?> execute({
    required String executable,
    required String shellKind,
    required String command,
    String? workingDirectory,
    required void Function(bool stderr, Uint8List bytes) onOutput,
    required Duration timeout,
    required CancellationToken cancel,
  });
}

/// Platform implementation: Windows uses CreateProcessW + Job Object + NUL stdin + separate pipes so
/// cmd.exe preserves raw quoting, PowerShell uses UTF-8 EncodedCommand, and cancel/timeout kills the whole tree.
/// macOS/Linux use `Process.start` with stdin closed immediately.
class PlatformLocalCommandExecutor implements LocalCommandExecutor {
  const PlatformLocalCommandExecutor();

  @override
  Future<int?> execute({
    required String executable,
    required String shellKind,
    required String command,
    String? workingDirectory,
    required void Function(bool stderr, Uint8List bytes) onOutput,
    required Duration timeout,
    required CancellationToken cancel,
  }) async {
    if (cancel.isCancelled) throw const _Cancelled();
    if (timeout <= Duration.zero) throw const _TimedOut();
    if (workingDirectory != null && workingDirectory.isNotEmpty) {
      if (!Directory(workingDirectory).existsSync()) {
        onOutput(true, Uint8List.fromList(utf8.encode('Directory not found: $workingDirectory\n')));
        return 1;
      }
    }
    if (Platform.isWindows) {
      return _executeWindows(
        executable: executable,
        shellKind: shellKind,
        command: command,
        workingDirectory: workingDirectory,
        onOutput: onOutput,
        timeout: timeout,
        cancel: cancel,
      );
    }
    return _executeUnix(
      executable: executable,
      command: command,
      workingDirectory: workingDirectory,
      onOutput: onOutput,
      timeout: timeout,
      cancel: cancel,
    );
  }

  /// Encodes a PowerShell script as UTF-16LE Base64 suitable for `-EncodedCommand`.
  static String encodePowerShellRaw(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xff;
      bytes[i * 2 + 1] = (units[i] >> 8) & 0xff;
    }
    return base64.encode(bytes);
  }

  /// Builds the PowerShell UTF-16LE base64 payload forcing UTF-8 I/O, optional cwd, and exit-status propagation.
  static String encodePowerShellCommand(String command, {String? workingDirectory}) {
    final cwdBlock = workingDirectory == null || workingDirectory.isEmpty
        ? ''
        : '\$__sshairy_cwd = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('
              "'${base64.encode(utf8.encode(workingDirectory))}'))\n"
              'if (-not [System.IO.Directory]::Exists(\$__sshairy_cwd)) { '
              '[Console]::Error.WriteLine("Directory not found: \$__sshairy_cwd"); exit 1 }\n'
              'Set-Location -LiteralPath \$__sshairy_cwd -ErrorAction Stop\n';
    final script =
        '\$OutputEncoding = [Console]::InputEncoding = [Console]::OutputEncoding = '
        '[System.Text.UTF8Encoding]::new(\$false)\n'
        '$cwdBlock'
        '\$global:LASTEXITCODE = 0\n'
        '$command\n'
        '\$__sshairy_ok = \$?\n'
        'if (-not \$__sshairy_ok) { if (\$LASTEXITCODE -and \$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE } else { exit 1 } }\n'
        'if (\$LASTEXITCODE -and \$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }\n';
    return encodePowerShellRaw(script);
  }

  /// Builds a remote SSH exec command for Windows OpenSSH (independent of whether remote sshd uses cmd or PowerShell).
  static String buildRemoteWindowsSshCommand({
    required String shellKind,
    required String command,
    String? workingDirectory,
  }) {
    if (shellKind == 'cmd') {
      if (command.contains('\n') || command.contains('\r')) {
        throw const FormatException('cmd single line only');
      }
      final cmdB64 = base64.encode(utf8.encode(command));
      final cwdB64 = workingDirectory == null || workingDirectory.isEmpty
          ? ''
          : base64.encode(utf8.encode(workingDirectory));
      final script =
          '\$OutputEncoding = [Console]::InputEncoding = [Console]::OutputEncoding = '
          '[System.Text.UTF8Encoding]::new(\$false)\n'
          'try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch {}\n'
          '\$utf8Strict = [System.Text.UTF8Encoding]::new(\$false, \$true)\n'
          '\$utf8Out = [System.Text.UTF8Encoding]::new(\$false)\n'
          '\$oem = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)\n'
          '\$cmdText = \$utf8Out.GetString([System.Convert]::FromBase64String(\'$cmdB64\'))\n'
          '\$psi = [System.Diagnostics.ProcessStartInfo]::new(\'cmd.exe\', \'/d /s /c "chcp 65001>nul & \' + \$cmdText + \'"\')\n'
          '\$psi.UseShellExecute = \$false\n'
          '\$psi.RedirectStandardInput = \$true\n'
          '\$psi.RedirectStandardOutput = \$true\n'
          '\$psi.RedirectStandardError = \$true\n'
          '${cwdB64.isEmpty ? '' : '\$cwd = \$utf8Out.GetString([System.Convert]::FromBase64String(\'$cwdB64\'))\n'
              'if (-not [System.IO.Directory]::Exists(\$cwd)) { [Console]::Error.WriteLine("Directory not found: \$cwd"); exit 1 }\n'
              '\$psi.WorkingDirectory = \$cwd\n'}'
          '\$p = [System.Diagnostics.Process]::Start(\$psi)\n'
          '\$p.StandardInput.Close()\n'
          '\$outMs = [System.IO.MemoryStream]::new()\n'
          '\$errMs = [System.IO.MemoryStream]::new()\n'
          '\$outTask = \$p.StandardOutput.BaseStream.CopyToAsync(\$outMs)\n'
          '\$errTask = \$p.StandardError.BaseStream.CopyToAsync(\$errMs)\n'
          '\$p.WaitForExit()\n'
          '[System.Threading.Tasks.Task]::WaitAll(@(\$outTask, \$errTask))\n'
          'function Write-Decoded([byte[]]\$raw, [System.IO.Stream]\$dst) {\n'
          '  if (\$raw.Length -eq 0) { return }\n'
          '  try { [void]\$utf8Strict.GetString(\$raw); \$dst.Write(\$raw, 0, \$raw.Length) }\n'
          '  catch { \$conv = \$utf8Out.GetBytes(\$oem.GetString(\$raw)); \$dst.Write(\$conv, 0, \$conv.Length) }\n'
          '  \$dst.Flush()\n'
          '}\n'
          'Write-Decoded \$outMs.ToArray() ([Console]::OpenStandardOutput())\n'
          'Write-Decoded \$errMs.ToArray() ([Console]::OpenStandardError())\n'
          'exit \$p.ExitCode\n';
      return 'powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand ${encodePowerShellRaw(script)}';
    }
    final exe = shellKind == 'pwsh' ? 'pwsh' : 'powershell.exe';
    final encoded = encodePowerShellCommand(command, workingDirectory: workingDirectory);
    return '$exe -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded';
  }

  /// Builds the exact raw Windows command line passed to CreateProcessW.
  static String buildWindowsCommandLine(String executable, String shellKind, String command) {
    final exe = _quoteWinExe(executable);
    if (shellKind == 'cmd') {
      if (command.contains('\n') || command.contains('\r')) {
        throw const FormatException('cmd single line only');
      }
      // /d disables AutoRun registry commands; /s strips only the single outer pair of quotes.
      return '$exe /d /s /c "chcp 65001>nul & $command"';
    }
    final encoded = encodePowerShellCommand(command);
    return '$exe -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded';
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

class _TimedOut implements Exception {
  const _TimedOut();
}

Future<int?> _executeUnix({
  required String executable,
  required String command,
  String? workingDirectory,
  required void Function(bool stderr, Uint8List bytes) onOutput,
  required Duration timeout,
  required CancellationToken cancel,
}) async {
  final process = await Process.start(executable, ['-c', command], workingDirectory: workingDirectory);
  unawaited(process.stdin.close().catchError((Object _) {}));
  var killed = false, timedOut = false, cancelled = false;
  void terminate() {
    if (killed) return;
    killed = true;
    process.kill(ProcessSignal.sigkill);
  }

  final timer = Timer(timeout, () {
    timedOut = true;
    terminate();
  });
  unawaited(
    cancel.whenCancelled.then((_) {
      cancelled = true;
      terminate();
    }),
  );
  final outDone = process.stdout.listen((chunk) {
    if (!cancelled && !timedOut) onOutput(false, Uint8List.fromList(chunk));
  }).asFuture<void>();
  final errDone = process.stderr.listen((chunk) {
    if (!cancelled && !timedOut) onOutput(true, Uint8List.fromList(chunk));
  }).asFuture<void>();
  try {
    final code = await process.exitCode;
    await Future.wait([outDone, errDone]);
    if (cancelled) throw const _Cancelled();
    if (timedOut) throw const _TimedOut();
    return code;
  } finally {
    timer.cancel();
  }
}

Future<int?> _executeWindows({
  required String executable,
  required String shellKind,
  required String command,
  String? workingDirectory,
  required void Function(bool stderr, Uint8List bytes) onOutput,
  required Duration timeout,
  required CancellationToken cancel,
}) async {
  final commandLine = PlatformLocalCommandExecutor.buildWindowsCommandLine(executable, shellKind, command);
  final events = ReceivePort();
  final done = Completer<int?>();
  SendPort? control;
  var terminated = false, timedOut = false, cancelled = false;

  void requestStop() {
    if (terminated) return;
    terminated = true;
    control?.send('kill');
  }

  final timer = Timer(timeout, () {
    timedOut = true;
    requestStop();
  });
  unawaited(
    cancel.whenCancelled.then((_) {
      cancelled = true;
      requestStop();
    }),
  );

  events.listen((dynamic message) {
    if (message == null) {
      if (!done.isCompleted) done.completeError(StateError('Local command worker exited unexpectedly'));
      return;
    }
    if (message is! List || message.isEmpty) return;
    switch (message[0]) {
      case 'control':
        control = message[1] as SendPort;
        if (terminated) control!.send('kill');
      case 'stdout':
        if (!cancelled && !timedOut) onOutput(false, message[1] as Uint8List);
      case 'stderr':
        if (!cancelled && !timedOut) onOutput(true, message[1] as Uint8List);
      case 'exit':
        if (!done.isCompleted) done.complete(message[1] as int?);
      case 'error':
        if (!done.isCompleted) done.completeError(StateError('${message[1]}'));
    }
  });

  try {
    await Isolate.spawn(
      _runWindowsProcess,
      [events.sendPort, executable, commandLine, workingDirectory, shellKind == 'cmd'],
      onError: events.sendPort,
      onExit: events.sendPort,
    );
    final code = await done.future;
    if (cancelled) throw const _Cancelled();
    if (timedOut) throw const _TimedOut();
    return code;
  } finally {
    timer.cancel();
    events.close();
  }
}

Future<void> _runWindowsProcess(List<Object?> args) async {
  final main = args[0] as SendPort;
  final executable = args[1] as String;
  final commandLine = args[2] as String;
  final workingDirectory = args[3] as String?;
  final isCmd = args[4] as bool;
  final commands = ReceivePort();
  main.send(['control', commands.sendPort]);

  final api = _WinKernel();
  Pointer<Void> process = nullptr, thread = nullptr, job = nullptr;
  Pointer<Void> outRead = nullptr, errRead = nullptr;
  final outDone = Completer<void>(), errDone = Completer<void>();
  var killRequested = false, started = false, finished = false;
  Timer? poll;

  void terminateTree() {
    killRequested = true;
    if (!started || finished) return;
    if (job != nullptr) api.terminateJob(job, 1);
    if (process != nullptr) api.terminateProcess(process, 1);
  }

  commands.listen((dynamic message) {
    if (message == 'kill') {
      terminateTree();
    } else if (message is List && message[0] == 'pipeDone') {
      final isErr = message[1] as bool;
      final target = isErr ? errDone : outDone;
      if (!target.isCompleted) target.complete();
    }
  });

  try {
    final spawned = _spawnWindows(api, executable, commandLine, workingDirectory);
    process = spawned.process;
    thread = spawned.thread;
    job = spawned.job;
    outRead = spawned.outRead;
    errRead = spawned.errRead;
    started = true;

    await Isolate.spawn(_drainPipe, [outRead.address, false, isCmd, main, commands.sendPort]);
    outRead = nullptr;
    await Isolate.spawn(_drainPipe, [errRead.address, true, isCmd, main, commands.sendPort]);
    errRead = nullptr;

    if (killRequested) {
      terminateTree();
    } else if (api.resumeThread(thread) == 0xffffffff) {
      throw StateError('Local process resume failed');
    }
    api.close(thread);
    thread = nullptr;

    final exitCompleter = Completer<int?>();
    poll = Timer.periodic(const Duration(milliseconds: 15), (_) {
      final status = calloc<Uint32>();
      try {
        final queried = api.getExitCode(process, status) != 0;
        if (!queried || status.value != 259) {
          poll?.cancel();
          if (!exitCompleter.isCompleted) exitCompleter.complete(queried ? status.value : null);
        }
      } finally {
        calloc.free(status);
      }
    });

    final exitCode = await exitCompleter.future;
    finished = true;
    // Wait briefly for pipe readers after process exit; if a grandchild still holds a pipe, killing job closes it.
    if (killRequested && job != nullptr) api.terminateJob(job, 1);
    await Future.wait([outDone.future, errDone.future]);
    main.send(['exit', killRequested ? null : exitCode]);
  } on Object catch (error) {
    terminateTree();
    main.send(['error', error.toString()]);
  } finally {
    poll?.cancel();
    if (outRead != nullptr) api.close(outRead);
    if (errRead != nullptr) api.close(errRead);
    if (thread != nullptr) api.close(thread);
    if (process != nullptr) api.close(process);
    if (job != nullptr) api.close(job);
    commands.close();
  }
}

void _drainPipe(List<Object> args) {
  final handle = Pointer<Void>.fromAddress(args[0] as int);
  final isErr = args[1] as bool;
  final transcodeOem = args[2] as bool;
  final main = args[3] as SendPort;
  final owner = args[4] as SendPort;
  final api = _WinKernel();
  final buffer = calloc<Uint8>(8192);
  final count = calloc<Uint32>();
  final pending = BytesBuilder(copy: false);

  void emitBytes(Uint8List raw) {
    if (raw.isEmpty) return;
    if (!transcodeOem) {
      main.send([isErr ? 'stderr' : 'stdout', raw]);
      return;
    }
    try {
      utf8.decode(raw, allowMalformed: false);
      main.send([isErr ? 'stderr' : 'stdout', raw]);
    } on FormatException {
      // cmd.exe built-ins write the startup OEM code page to pipes even after `chcp 65001`.
      main.send([isErr ? 'stderr' : 'stdout', _oemToUtf8(api, raw)]);
    }
  }

  try {
    while (api.read(handle, buffer.cast(), 8192, count, nullptr) != 0 && count.value > 0) {
      final chunk = Uint8List.fromList(buffer.asTypedList(count.value));
      if (!transcodeOem) {
        emitBytes(chunk);
        continue;
      }
      pending.add(chunk);
      final bytes = pending.takeBytes();
      final lastLf = bytes.lastIndexOf(0x0a);
      if (lastLf >= 0) {
        emitBytes(Uint8List.sublistView(bytes, 0, lastLf + 1));
        if (lastLf + 1 < bytes.length) pending.add(Uint8List.sublistView(bytes, lastLf + 1));
      } else if (bytes.length >= 4096) {
        emitBytes(bytes);
      } else {
        pending.add(bytes);
      }
    }
    if (pending.isNotEmpty) emitBytes(pending.takeBytes());
  } finally {
    api.close(handle);
    calloc.free(buffer);
    calloc.free(count);
    owner.send(['pipeDone', isErr]);
  }
}

Uint8List _oemToUtf8(_WinKernel api, Uint8List bytes) {
  final src = calloc<Uint8>(bytes.length);
  try {
    src.asTypedList(bytes.length).setAll(0, bytes);
    const cpOem = 1; // CP_OEMCP
    final wideLen = api.multiByteToWideChar(cpOem, 0, src.cast(), bytes.length, nullptr, 0);
    if (wideLen <= 0) return bytes;
    final wide = calloc<Uint16>(wideLen);
    try {
      final written = api.multiByteToWideChar(cpOem, 0, src.cast(), bytes.length, wide, wideLen);
      if (written <= 0) return bytes;
      return Uint8List.fromList(utf8.encode(String.fromCharCodes(wide.asTypedList(written))));
    } finally {
      calloc.free(wide);
    }
  } finally {
    calloc.free(src);
  }
}

class _SpawnedWindows {
  _SpawnedWindows(this.process, this.thread, this.job, this.outRead, this.errRead);
  final Pointer<Void> process, thread, job, outRead, errRead;
}

_SpawnedWindows _spawnWindows(
  _WinKernel api,
  String executable,
  String commandLine,
  String? workingDirectory,
) {
  final sa = calloc<_SecurityAttributes>();
  final outRead = calloc<Pointer<Void>>(), outWrite = calloc<Pointer<Void>>();
  final errRead = calloc<Pointer<Void>>(), errWrite = calloc<Pointer<Void>>();
  final startup = calloc<_StartupInfo>(), process = calloc<_ProcessInfo>();
  Pointer<Void> stdinNull = nullptr, job = nullptr;
  final exe = executable.toNativeUtf16();
  final cmd = commandLine.toNativeUtf16();
  final nulName = 'NUL'.toNativeUtf16();
  final dir = workingDirectory?.toNativeUtf16();
  var success = false;
  try {
    sa.ref.nLength = sizeOf<_SecurityAttributes>();
    sa.ref.lpSecurityDescriptor = nullptr;
    sa.ref.bInheritHandle = 1;

    if (api.createPipe(outRead, outWrite, sa, 0) == 0 || api.createPipe(errRead, errWrite, sa, 0) == 0) {
      throw StateError('Local exec pipe failed');
    }
    if (api.setHandleInfo(outRead.value, 1, 0) == 0 || api.setHandleInfo(errRead.value, 1, 0) == 0) {
      throw StateError('Local exec handle inheritance failed');
    }
    stdinNull = api.createFile(nulName, 0x80000000, 3, sa, 3, 0, nullptr);
    if (stdinNull.address == -1 || stdinNull == nullptr) {
      throw StateError('Local exec NUL stdin failed');
    }

    startup.ref.cb = sizeOf<_StartupInfo>();
    startup.ref.flags = 0x00000100; // STARTF_USESTDHANDLES
    startup.ref.stdinHandle = stdinNull;
    startup.ref.stdoutHandle = outWrite.value;
    startup.ref.stderrHandle = errWrite.value;

    const createNoWindow = 0x08000000;
    const createSuspended = 0x00000004;
    if (api.createProcess(
          exe,
          cmd,
          nullptr,
          nullptr,
          1,
          createNoWindow | createSuspended,
          nullptr,
          dir ?? nullptr,
          startup,
          process,
        ) ==
        0) {
      throw StateError('Local exec process start failed');
    }

    // Close child-side handles in parent immediately so EOF arrives when the child exits.
    api.close(outWrite.value);
    outWrite.value = nullptr;
    api.close(errWrite.value);
    errWrite.value = nullptr;
    api.close(stdinNull);
    stdinNull = nullptr;

    job = api.createJob(nullptr, nullptr);
    if (job == nullptr) throw StateError('Local exec job failed');
    final limits = calloc<Uint8>(144);
    try {
      ByteData.sublistView(limits.asTypedList(144)).setUint32(16, 0x00002000, Endian.little);
      if (api.setJobInfo(job, 9, limits.cast(), 144) == 0 || api.assignJob(job, process.ref.process) == 0) {
        throw StateError('Local exec job assignment failed');
      }
    } finally {
      calloc.free(limits);
    }

    success = true;
    return _SpawnedWindows(process.ref.process, process.ref.thread, job, outRead.value, errRead.value);
  } finally {
    if (!success) {
      if (process.ref.process != nullptr) api.terminateProcess(process.ref.process, 1);
      for (final h in [
        outRead.value,
        outWrite.value,
        errRead.value,
        errWrite.value,
        stdinNull,
        process.ref.process,
        process.ref.thread,
        job,
      ]) {
        if (h != nullptr && h.address != -1) api.close(h);
      }
    }
    for (final p in [sa, outRead, outWrite, errRead, errWrite, startup, process, exe, cmd, nulName]) {
      calloc.free(p);
    }
    if (dir != null) calloc.free(dir);
  }
}

String _quoteWinExe(String value) => '"${value.replaceAll('"', '')}"';

final class _SecurityAttributes extends Struct {
  @Uint32()
  external int nLength;
  external Pointer<Void> lpSecurityDescriptor;
  @Int32()
  external int bInheritHandle;
}

final class _StartupInfo extends Struct {
  @Uint32()
  external int cb;
  external Pointer<Void> reserved;
  external Pointer<Void> desktop;
  external Pointer<Void> title;
  @Uint32()
  external int x;
  @Uint32()
  external int y;
  @Uint32()
  external int xSize;
  @Uint32()
  external int ySize;
  @Uint32()
  external int xChars;
  @Uint32()
  external int yChars;
  @Uint32()
  external int fill;
  @Uint32()
  external int flags;
  @Uint16()
  external int show;
  @Uint16()
  external int reservedSize;
  external Pointer<Void> reserved2;
  external Pointer<Void> stdinHandle;
  external Pointer<Void> stdoutHandle;
  external Pointer<Void> stderrHandle;
}

final class _ProcessInfo extends Struct {
  external Pointer<Void> process;
  external Pointer<Void> thread;
  @Uint32()
  external int pid;
  @Uint32()
  external int tid;
}

class _WinKernel {
  final _dll = DynamicLibrary.open('kernel32.dll');
  late final createPipe = _dll
      .lookupFunction<
        Int32 Function(Pointer<Pointer<Void>>, Pointer<Pointer<Void>>, Pointer<_SecurityAttributes>, Uint32),
        int Function(Pointer<Pointer<Void>>, Pointer<Pointer<Void>>, Pointer<_SecurityAttributes>, int)
      >('CreatePipe');
  late final setHandleInfo = _dll
      .lookupFunction<Int32 Function(Pointer<Void>, Uint32, Uint32), int Function(Pointer<Void>, int, int)>(
        'SetHandleInformation',
      );
  late final createFile = _dll
      .lookupFunction<
        Pointer<Void> Function(
          Pointer<Utf16>,
          Uint32,
          Uint32,
          Pointer<_SecurityAttributes>,
          Uint32,
          Uint32,
          Pointer<Void>,
        ),
        Pointer<Void> Function(Pointer<Utf16>, int, int, Pointer<_SecurityAttributes>, int, int, Pointer<Void>)
      >('CreateFileW');
  late final createProcess = _dll
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Void>,
          Pointer<Void>,
          Int32,
          Uint32,
          Pointer<Void>,
          Pointer<Utf16>,
          Pointer<_StartupInfo>,
          Pointer<_ProcessInfo>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Void>,
          Pointer<Void>,
          int,
          int,
          Pointer<Void>,
          Pointer<Utf16>,
          Pointer<_StartupInfo>,
          Pointer<_ProcessInfo>,
        )
      >('CreateProcessW');
  late final createJob = _dll
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf16>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf16>)
      >('CreateJobObjectW');
  late final setJobInfo = _dll
      .lookupFunction<
        Int32 Function(Pointer<Void>, Int32, Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int, Pointer<Void>, int)
      >('SetInformationJobObject');
  late final assignJob = _dll
      .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
        'AssignProcessToJobObject',
      );
  late final terminateJob = _dll
      .lookupFunction<Int32 Function(Pointer<Void>, Uint32), int Function(Pointer<Void>, int)>('TerminateJobObject');
  late final terminateProcess = _dll
      .lookupFunction<Int32 Function(Pointer<Void>, Uint32), int Function(Pointer<Void>, int)>('TerminateProcess');
  late final resumeThread = _dll.lookupFunction<Uint32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
    'ResumeThread',
  );
  late final getExitCode = _dll
      .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint32>), int Function(Pointer<Void>, Pointer<Uint32>)>(
        'GetExitCodeProcess',
      );
  late final close = _dll.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('CloseHandle');
  late final read = _dll
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Void>, int, Pointer<Uint32>, Pointer<Void>)
      >('ReadFile');
  late final multiByteToWideChar = _dll
      .lookupFunction<
        Int32 Function(Uint32, Uint32, Pointer<Void>, Int32, Pointer<Uint16>, Int32),
        int Function(int, int, Pointer<Void>, int, Pointer<Uint16>, int)
      >('MultiByteToWideChar');
}
