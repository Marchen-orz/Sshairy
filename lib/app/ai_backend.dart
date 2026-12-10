import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import '../features/ai/api.dart';
import '../features/connections/api.dart';
import '../features/hosts/api.dart';
import '../features/terminal/api.dart';
import '../foundation/cancellation.dart';
import '../foundation/ids.dart';
import '../platform/local_agent_exec.dart';

/// Agent connections use the same trust and authentication path as terminals, without answering challenges.
/// On desktop platforms, when [localShells] is supplied, the reserved [localAgentHostId] target executes locally.
class SshAgentBackend implements AgentBackend {
  SshAgentBackend(
    this._connections,
    this._hosts, {
    Map<HostId, String> Function()? systems,
    this._localShells,
    this._focusedLocalShell,
    this._localLabel,
    LocalCommandExecutor? localExecutor,
  }) : _systems = systems ?? (() => const {}),
       _localExecutor = localExecutor ?? const PlatformLocalCommandExecutor();

  final ConnectionManager _connections;
  final List<Host> Function() _hosts;
  final Map<HostId, String> Function() _systems;
  final List<LocalShell> Function()? _localShells;
  final LocalShellKind? Function()? _focusedLocalShell;
  final String Function()? _localLabel;
  final LocalCommandExecutor _localExecutor;

  Map<AgentShellKind, LocalShell> _resolvedLocalShells() {
    final discovered = _localShells?.call();
    if (discovered == null || discovered.isEmpty) return const {};
    final map = <AgentShellKind, LocalShell>{};
    for (final shell in discovered) {
      final kind = _mapLocalShellKind(shell.kind);
      if (kind != null) map.putIfAbsent(kind, () => shell);
    }
    return map;
  }

  static AgentShellKind? _mapLocalShellKind(LocalShellKind kind) => switch (kind) {
    LocalShellKind.pwsh => AgentShellKind.pwsh,
    LocalShellKind.powershell => AgentShellKind.powershell,
    LocalShellKind.cmd => AgentShellKind.cmd,
    LocalShellKind.sh || LocalShellKind.bash || LocalShellKind.zsh || LocalShellKind.unix => AgentShellKind.posix,
    LocalShellKind.gitBash || LocalShellKind.fish => null,
  };

  static List<AgentShellKind> _orderedShells(Map<AgentShellKind, LocalShell> map) {
    const order = [AgentShellKind.pwsh, AgentShellKind.powershell, AgentShellKind.cmd, AgentShellKind.posix];
    return [
      for (final kind in order)
        if (map.containsKey(kind)) kind,
    ];
  }

  AgentHost? _localHost(Iterable<Host> saved) {
    final shells = _orderedShells(_resolvedLocalShells());
    if (shells.isEmpty) return null;
    if (saved.any((entry) => !entry.transient && entry.id == localAgentHostId)) return null;
    final label = _localLabel?.call() ?? Platform.localHostname;
    final system = switch (Platform.operatingSystem) {
      'windows' => 'Windows (${shells.map((s) => s.name).join('/')})',
      'macos' => 'macOS (POSIX sh)',
      'linux' => 'Linux (POSIX sh)',
      final other => other,
    };
    return AgentHost(localAgentHostId, label, system: system, local: true, shells: shells);
  }

  @override
  List<AgentHost> get hosts {
    final saved = _hosts();
    final systems = _systems();
    final local = _localHost(saved);
    return List.unmodifiable([
      ?local,
      for (final host in saved)
        if (!host.transient) AgentHost(host.id, host.label, notes: host.aiNotes, system: systems[host.id]),
    ]);
  }

  @override
  Future<AgentTarget> prepare(HostId host, CancellationToken cancel) async {
    if (cancel.isCancelled) throw const AgentFailure('cancelled');
    if (host == localAgentHostId) {
      final map = _resolvedLocalShells();
      final ordered = _orderedShells(map);
      if (ordered.isEmpty || _hosts().any((entry) => !entry.transient && entry.id == localAgentHostId)) {
        throw const AgentFailure('hostUnavailable');
      }
      final focused = _focusedLocalShell?.call();
      final focusedMapped = focused == null ? null : _mapLocalShellKind(focused);
      final preferred = focusedMapped != null && map.containsKey(focusedMapped) ? focusedMapped : ordered.first;
      final label = _localLabel?.call() ?? Platform.localHostname;
      return _LocalAgentTarget(
        display: 'local@$label',
        shells: map,
        availableShells: ordered,
        defaultShell: preferred,
        executor: _localExecutor,
      );
    }
    final resolved = _hosts().where((entry) => !entry.transient && entry.id == host).firstOrNull;
    if (resolved == null) throw const AgentFailure('hostUnavailable');
    final prompts = _RefuseChallenges();
    TransportLease? lease;
    try {
      lease = await _connections.acquire(resolved, prompts, purpose: LeasePurpose.exec, cancel: cancel);
      final target = _SshAgentTarget(lease, () => _hosts().any((entry) => !entry.transient && entry.id == host));
      if (cancel.isCancelled) throw const AgentFailure('cancelled');
      if (!target.current) throw const AgentFailure('scopeChanged');
      return target;
    } on Object catch (error) {
      lease?.release();
      if (error is AgentFailure) rethrow;
      if (cancel.isCancelled || error is ConnectError && error.kind == ConnectFailure.cancelled) {
        throw const AgentFailure('cancelled');
      }
      if (prompts.trustRequested || error is ConnectError && error.kind == ConnectFailure.hostKeyRejected) {
        throw const AgentFailure('hostTrustRequired');
      }
      if (prompts.secretRequested || error is ConnectError && error.kind == ConnectFailure.auth) {
        throw const AgentFailure('authenticationRequired');
      }
      throw const AgentFailure('connectionFailed');
    }
  }
}

class _LocalAgentTarget implements AgentTarget {
  _LocalAgentTarget({
    required this.display,
    required this._shells,
    required this.availableShells,
    required this.defaultShell,
    required this._executor,
  });

  final Map<AgentShellKind, LocalShell> _shells;
  final LocalCommandExecutor _executor;
  var _released = false;

  @override
  HostId get hostId => localAgentHostId;

  @override
  String get identity => jsonEncode(['local', Platform.operatingSystem, Platform.localHostname]);

  @override
  final String display;

  @override
  bool get current => !_released;

  @override
  final AgentShellKind defaultShell;

  @override
  final List<AgentShellKind> availableShells;

  @override
  AgentTargetOs get os => Platform.isWindows
      ? AgentTargetOs.windows
      : Platform.isMacOS
      ? AgentTargetOs.darwin
      : AgentTargetOs.linux;

  @override
  bool get isWindows => os == AgentTargetOs.windows;

  void _check(CancellationToken cancel) {
    if (cancel.isCancelled) throw const AgentFailure('cancelled');
    if (!current) throw const AgentFailure('scopeChanged');
  }

  @override
  Future<bool> supportsPosix(CancellationToken cancel) async {
    _check(cancel);
    return availableShells.isNotEmpty;
  }

  @override
  Future<int?> execute(
    String command,
    void Function(bool stderr, Uint8List bytes) output, {
    required Duration timeout,
    required CancellationToken cancel,
    String? cwd,
    AgentShellKind? shell,
  }) async {
    _check(cancel);
    if (command.trim().isEmpty ||
        command.length > 32768 ||
        utf8.encode(command).length > 65536 ||
        command.contains('\x00')) {
      throw const AgentFailure('invalidCommand');
    }
    if (timeout <= Duration.zero || timeout > const Duration(seconds: 300)) {
      throw const AgentFailure('invalidCommand');
    }
    final chosen = shell ?? defaultShell;
    final executable = _shells[chosen]?.executable;
    if (executable == null) throw const AgentFailure('unsupported');
    if (chosen == AgentShellKind.cmd && (command.contains('\n') || command.contains('\r'))) {
      throw const AgentFailure('invalidCommand');
    }
    try {
      return await _executor.execute(
        executable: executable,
        shellKind: chosen.name,
        command: command,
        workingDirectory: cwd,
        onOutput: output,
        timeout: timeout,
        cancel: cancel,
      );
    } on FormatException {
      throw const AgentFailure('invalidCommand');
    }
  }

  @override
  void release() {
    _released = true;
  }
}

class _RefuseChallenges implements ConnectPrompts {
  var trustRequested = false, secretRequested = false;

  @override
  Future<TrustChoice> hostKey(HostKeyPrompt prompt) async {
    trustRequested = true;
    return TrustChoice.reject;
  }

  @override
  Future<SecretAnswer?> secret(SecretRequest request) async {
    secretRequested = true;
    return null;
  }
}

class _SshAgentTarget implements AgentTarget {
  _SshAgentTarget(this._lease, this._exists);

  final TransportLease _lease;
  final bool Function() _exists;
  var _released = false;
  bool? _supported;
  AgentTargetOs _os = AgentTargetOs.linux;
  AgentShellKind _defaultShell = AgentShellKind.posix;
  List<AgentShellKind> _availableShells = const [AgentShellKind.posix];

  // Fixed code checks only the adapter's prerequisites (Linux, macOS Darwin, BSD Unix or Windows OpenSSH).
  static const _posixProbe =
      'sh -c \'os=\$(uname -s); case "\$os" in Linux|Darwin|FreeBSD|OpenBSD|NetBSD) '
      'command -v sh >/dev/null 2>&1 && printf "sshairy-posix-v1:%s" "\$os" ;; esac\'';

  static final _windowsProbe =
      'powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand '
      '${PlatformLocalCommandExecutor.encodePowerShellRaw(r"""$OutputEncoding = [Console]::InputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$s = @()
if (Get-Command pwsh -ErrorAction SilentlyContinue) { $s += 'pwsh' }
if (Get-Command powershell -ErrorAction SilentlyContinue) { $s += 'powershell' }
if (Get-Command cmd.exe -ErrorAction SilentlyContinue) { $s += 'cmd' }
[Console]::Out.Write("sshairy-win-v1:" + ($s -join ','))""")}';

  @override
  HostId get hostId => _lease.identity.hostId;

  @override
  String get identity => jsonEncode([_lease.identity.transportId.value, _lease.identity.configKey]);

  @override
  String get display {
    final identity = _lease.identity;
    final address = identity.address.contains(':') ? '[${identity.address}]' : identity.address;
    return '${identity.username}@$address:${identity.port}';
  }

  @override
  bool get current => !_released && _exists() && _lease.isCurrent;

  @override
  AgentShellKind get defaultShell => _defaultShell;

  @override
  List<AgentShellKind> get availableShells => _availableShells;

  @override
  AgentTargetOs get os => _os;

  @override
  bool get isWindows => _os == AgentTargetOs.windows;

  void _check(CancellationToken cancel) {
    if (cancel.isCancelled) throw const AgentFailure('cancelled');
    if (!current) throw const AgentFailure('scopeChanged');
  }

  @override
  Future<bool> supportsPosix(CancellationToken cancel) async {
    _check(cancel);
    if (_supported case final cached?) return cached;
    final posix = await _lease.exec(_posixProbe, limit: 128, timeout: const Duration(seconds: 10), cancel: cancel);
    _check(cancel);
    if (posix.exitCode == 0 && !posix.truncated && posix.stderr.isEmpty) {
      final tag = utf8.decode(posix.stdout, allowMalformed: true).trim();
      final detected = switch (tag) {
        'sshairy-posix-v1' || 'sshairy-posix-v1:Linux' => AgentTargetOs.linux,
        'sshairy-posix-v1:Darwin' => AgentTargetOs.darwin,
        'sshairy-posix-v1:FreeBSD' || 'sshairy-posix-v1:OpenBSD' || 'sshairy-posix-v1:NetBSD' => AgentTargetOs.unix,
        _ => null,
      };
      if (detected != null) {
        _os = detected;
        _defaultShell = AgentShellKind.posix;
        _availableShells = const [AgentShellKind.posix];
        return _supported = true;
      }
    }
    final win = await _lease.exec(_windowsProbe, limit: 128, timeout: const Duration(seconds: 10), cancel: cancel);
    _check(cancel);
    if (win.exitCode == 0 && !win.truncated && win.stderr.isEmpty) {
      final tag = utf8.decode(win.stdout, allowMalformed: true).trim();
      if (tag.startsWith('sshairy-win-v1:')) {
        final rawShells = tag.substring('sshairy-win-v1:'.length).split(',').map((s) => s.trim()).toSet();
        final shells = <AgentShellKind>[
          if (rawShells.contains('pwsh')) AgentShellKind.pwsh,
          if (rawShells.contains('powershell') || rawShells.isEmpty) AgentShellKind.powershell,
          if (rawShells.contains('cmd')) AgentShellKind.cmd,
        ];
        _os = AgentTargetOs.windows;
        _availableShells = List.unmodifiable(shells);
        _defaultShell = shells.first;
        return _supported = true;
      }
    }
    return _supported = false;
  }

  @override
  Future<int?> execute(
    String command,
    void Function(bool stderr, Uint8List bytes) output, {
    required Duration timeout,
    required CancellationToken cancel,
    String? cwd,
    AgentShellKind? shell,
  }) async {
    _check(cancel);
    if (command.trim().isEmpty ||
        command.length > 32768 ||
        utf8.encode(command).length > 65536 ||
        command.contains('\x00')) {
      throw const AgentFailure('invalidCommand');
    }
    if (timeout <= Duration.zero || timeout > const Duration(seconds: 300)) {
      throw const AgentFailure('invalidCommand');
    }
    if (!await supportsPosix(cancel)) throw const AgentFailure('unsupported');
    _check(cancel);
    final chosen = shell ?? _defaultShell;
    if (!_availableShells.contains(chosen)) throw const AgentFailure('unsupported');
    final String wire;
    if (isWindows) {
      try {
        wire = PlatformLocalCommandExecutor.buildRemoteWindowsSshCommand(
          shellKind: chosen.name,
          command: command,
          workingDirectory: cwd,
        );
      } on FormatException {
        throw const AgentFailure('invalidCommand');
      }
    } else {
      wire = command;
    }
    return _lease.execStreaming(
      wire,
      onOutput: (chunk) => output(chunk.stream == ExecStream.stderr, chunk.bytes),
      timeout: timeout,
      cancel: cancel,
    );
  }

  @override
  void release() {
    if (_released) return;
    _released = true;
    _lease.release();
  }
}
