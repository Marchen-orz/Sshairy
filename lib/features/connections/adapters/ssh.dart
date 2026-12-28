import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/secret.dart';
import '../../../platform/local_paths.dart';
import '../../credentials/api.dart';
import '../../hosts/api.dart';
import '../application/host_trust.dart';
import '../application/connection_manager.dart';
import '../domain/prompts.dart';
import '../domain/transport.dart';
import 'attempt_prompts.dart';
import 'sftp_fs.dart';
import 'shell_processes.dart';
import 'ssh_agent.dart';
import 'ssh_exec.dart';
import 'proxy.dart';
import 'tunnel.dart';

class _SshShell implements ShellChannel {
  _SshShell(this._session);

  final SSHSession _session;

  @override
  Stream<Uint8List> get stdout => _session.stdout;
  @override
  Stream<Uint8List> get stderr => _session.stderr;
  @override
  Future<void> get done => _session.done;
  @override
  void write(Uint8List data) => _session.write(data);
  @override
  void resize(int cols, int rows) => _session.resizeTerminal(cols, rows);
  @override
  void close() => _session.channel.destroy();
}

class _UnmarkedSshShell extends _SshShell implements UnmarkedShell {
  _UnmarkedSshShell(super._session, this._transport) {
    _transport._processes.opened(this);
    done.whenComplete(() => _transport._processes.closed(this)).ignore();
  }

  final _SshTransport _transport;

  @override
  Future<int?> processId({Duration? timeout, CancellationToken? cancel}) => _transport._processes.find(this, () async {
    final result = await _transport.exec(shellProcessQuery, limit: 1 << 16, timeout: timeout, cancel: cancel);
    return utf8.decode(result.stdout, allowMalformed: true);
  });

  @override
  void close() {
    _transport._processes.closed(this);
    super.close();
  }
}

class _RouteLease {
  TransportLease? lease;

  void release() {
    lease?.release();
    lease = null;
  }
}

class _SshTransport implements Transport, StreamingTransport {
  _SshTransport(this._client, this._releaseRoute)
    : done = _client.done.catchError(
        (Object e) => throw TransportLost(switch (e) {
          SSHSocketError() => TransportEnd.network,
          SSHDisconnectError() => TransportEnd.closed,
          _ => TransportEnd.protocol,
        }),
      ) {
    done.ignore();
    _client.done.whenComplete(_releaseRoute).ignore();
  }

  final SSHClient _client;
  final void Function() _releaseRoute;

  /// MODULES §2: opening a channel waits at most this long; a late channel is closed when it arrives.
  static const _channelTimeout = Duration(seconds: 15);

  @override
  final Future<void> done;
  @override
  bool get isClosed => _client.isClosed;

  @override
  String? get serverVersion => _client.remoteVersion;

  /// Whether the server takes environment variables (sshd's AcceptEnv); null until a shell has tried.
  bool? _environmentAccepted;

  /// The attempt that is finding out. Other shells wait for it: dartssh2 leaves a refused channel half open, and
  /// each one uses up a place in sshd's MaxSessions.
  Future<void>? _environmentAttempt;
  final _processes = ShellProcesses();

  @override
  Future<ShellChannel> openShell({
    required int cols,
    required int rows,
    Map<String, String> environment = const {},
  }) async {
    final pty = SSHPtyConfig(type: 'xterm-256color', width: cols, height: rows);
    if (environment.isNotEmpty) {
      while (_environmentAccepted == null && _environmentAttempt != null) {
        await _environmentAttempt;
      }
      if (_environmentAccepted ?? true) {
        final attempt = _environmentAccepted == null ? Completer<void>() : null;
        if (attempt != null) _environmentAttempt = attempt.future;
        try {
          final session = await _channel(_client.shell(pty: pty, environment: environment));
          _environmentAccepted = true;
          return _SshShell(session);
        } on SSHChannelRequestError catch (e) {
          // dartssh2 closes the channel on any refused request; only a refused variable is worth a second try.
          if (!e.message.contains('environment')) rethrow;
          _environmentAccepted = false;
        } finally {
          if (attempt != null) {
            _environmentAttempt = null;
            attempt.complete();
          }
        }
      }
    }
    final session = await _channel(_client.shell(pty: pty));
    return environment.isEmpty ? _SshShell(session) : _UnmarkedSshShell(session, this);
  }

  @override
  Future<FileSystem> openFiles() async {
    final opening = SftpFileSystem.open(_client);
    try {
      return await opening.timeout(_channelTimeout);
    } on TimeoutException {
      opening.then((fs) => fs.close()).ignore();
      throw const ConnectError(ConnectFailure.network, 'channel open timed out');
    } on FsError catch (e) {
      throw ConnectError(ConnectFailure.network, e.detail);
    }
  }

  @override
  Future<ExecResult> exec(String command, {int limit = 1 << 20, Duration? timeout, CancellationToken? cancel}) =>
      runSshExec(() => _channel(_client.execute(command)), limit: limit, timeout: timeout, cancel: cancel);

  @override
  Future<int?> execStreaming(
    String command, {
    required void Function(ExecChunk) onOutput,
    Duration? timeout,
    CancellationToken? cancel,
  }) => runSshExecStreaming(
    () => _channel(_client.execute(command)),
    onOutput: onOutput,
    timeout: timeout,
    cancel: cancel,
  );

  @override
  Future<Tunnel> connectTo(String host, int port) async {
    final opening = _client.forwardLocal(host, port);
    try {
      return SshTunnel(await opening.timeout(_channelTimeout));
    } on TimeoutException {
      opening.then((channel) => channel.destroy()).ignore();
      throw const ConnectError(ConnectFailure.network, 'channel open timed out');
    } on Object catch (e) {
      throw ConnectError(ConnectFailure.network, '$e');
    }
  }

  @override
  Future<RemoteListener> listen(String host, int port) async {
    final opening = _client.forwardRemote(host: host, port: port);
    try {
      final forward = await opening.timeout(_channelTimeout);
      if (forward == null) throw const ConnectError(ConnectFailure.network, 'forward refused');
      return SshRemoteListener(_client, forward);
    } on TimeoutException {
      opening.then<void>((f) async {
        if (f != null) await SshRemoteListener(_client, f).close();
      }).ignore();
      throw const ConnectError(ConnectFailure.network, 'forward open timed out');
    } on Object catch (e) {
      if (e is ConnectError) rethrow;
      throw ConnectError(ConnectFailure.network, '$e');
    }
  }

  Future<SSHSession> _channel(Future<SSHSession> opening) async {
    try {
      return await opening.timeout(_channelTimeout);
    } on TimeoutException {
      opening.then((s) => s.channel.destroy()).ignore();
      throw const ConnectError(ConnectFailure.network, 'channel open timed out');
    }
  }

  @override
  void close() {
    _client.close();
    _releaseRoute();
  }
}

/// Dials and authenticates SSH transports for [ConnectionManager]. The host key is checked by [HostTrustService]
/// before any credential is sent.
class SshDialer {
  SshDialer(
    this._trust,
    this._secrets,
    this._options,
    this._keyById,
    this._jump, {
    this.onSaveAuthPolicy,
  });

  final Future<TransportLease> Function(List<Host>, ConnectPrompts, CancellationToken) _jump;

  final HostTrustService _trust;
  final ConnectionCredentials _secrets;
  final SshKey? Function(String id) _keyById;
  final Future<void> Function(Host host, AuthPolicy policy)? onSaveAuthPolicy;

  /// Read at each dial, so a changed setting applies to the next connection.
  final ({Duration timeout, Duration? keepAlive}) Function() _options;

  Future<Transport> dial(List<Host> route, ConnectPrompts prompts, CancellationToken cancel) async {
    final guarded = createAttemptPrompts(prompts, cancel);
    final attempt = _dial(route, guarded, prompts, cancel);
    try {
      return await Future.any([
        attempt,
        cancel.whenCancelled.then<Transport>((_) => throw const ConnectError(ConnectFailure.cancelled)),
      ]);
    } on Object {
      attempt.then((t) => t.close()).ignore();
      rethrow;
    } finally {
      guarded.detach();
    }
  }

  static AuthRetryMethod _retryMethodOf(AuthPolicy policy) {
    if (policy.usesKey && policy.usesPassword) return AuthRetryMethod.keyPassword;
    if (policy.usesKey) return AuthRetryMethod.key;
    if (policy.usesAgent) return AuthRetryMethod.agent;
    return AuthRetryMethod.password;
  }

  static AuthPolicy _policyFromRetry(AuthPolicy base, AuthRetryAnswer answer) {
    final usesKey = answer.method == AuthRetryMethod.key || answer.method == AuthRetryMethod.keyPassword;
    return AuthPolicy(
      methods: switch (answer.method) {
        AuthRetryMethod.password => const [AuthKind.password],
        AuthRetryMethod.key => const [AuthKind.key],
        AuthRetryMethod.keyPassword => const [AuthKind.key, AuthKind.password],
        AuthRetryMethod.agent => const [AuthKind.agent],
      },
      keyId: usesKey ? answer.keyId : null,
      keyPath: usesKey && answer.keyId == null ? answer.keyPath : null,
      allowInteractive: base.allowInteractive,
      forwardAgent: base.forwardAgent,
    );
  }

  static bool _samePolicy(AuthPolicy a, AuthPolicy b) => jsonEncode(a.toJson()) == jsonEncode(b.toJson());

  Future<Transport> _dial(
    List<Host> route,
    ConnectPrompts prompts,
    ConnectPrompts? routePrompts,
    CancellationToken cancel,
  ) async {
    final host = route.first;
    var policy = host.policy;
    Secret? overridePassword;
    var useSavedPassword = true;
    var rememberPolicy = false;
    Secret? rememberPassword;
    var retried = false;

    while (true) {
      if (cancel.isCancelled) throw const ConnectError(ConnectFailure.cancelled);
      final remember = <SecretRef, Secret>{};
      if (rememberPassword case final toRemember? when !host.transient) {
        remember[host.passwordRef] = toRemember;
      }

      Future<bool> askRetry() async {
        if (prompts is! AuthRetryPrompts) return false;
        final answer = await (prompts as AuthRetryPrompts).retryAuth(
          AuthRetryRequest(
            target: host.target,
            method: _retryMethodOf(policy),
            keyId: policy.keyId,
            keyPath: policy.keyPath,
            canRemember: !host.transient,
          ),
        );
        if (answer == null || cancel.isCancelled) throw const ConnectError(ConnectFailure.cancelled);
        policy = _policyFromRetry(host.policy, answer);
        overridePassword = answer.password;
        useSavedPassword = false;
        rememberPolicy = answer.remember && !host.transient;
        rememberPassword = answer.remember && !host.transient ? answer.password : null;
        retried = true;
        return true;
      }

      // Methods are offered in dartssh2's fixed order: key, then password, then keyboard-interactive.
      final List<SSHIdentity>? identities;
      try {
        identities = policy.usesKey
            ? await _loadKey(host, policy, prompts, remember)
            : policy.usesAgent
            ? await _agentKeys(policy)
            : null;
      } on ConnectError catch (e) {
        if (retried && (e.kind == ConnectFailure.keyFile || e.kind == ConnectFailure.agent) && await askRetry()) {
          continue;
        }
        rethrow;
      }

      final savedPassword = useSavedPassword && policy.usesPassword && !host.transient
          ? await _secrets.read(host.passwordRef)
          : null;
      var rejected = false, cancelled = false, passwordUsed = false;

      Future<String?> password() async {
        if (!policy.usesPassword || passwordUsed) return null;
        passwordUsed = true;
        if (overridePassword case final provided?) return provided.use();
        if (savedPassword != null) return savedPassword.use();
        final a = await prompts.secret(
          SecretRequest(SecretKind.password, canRemember: !host.transient, target: host.target),
        );
        if (a == null) {
          cancelled = true;
          return null;
        }
        if (a.remember) remember[host.passwordRef] = a.value;
        return a.value.use();
      }

      final options = _options();
      final SSHSocket socket;
      final routeLease = _RouteLease();

      try {
        if (route.length > 1) {
          // A shared jump dial has its own cancellation scope; one downstream waiter cannot cancel its prompts.
          routeLease.lease = await _jump(route.sublist(1), routePrompts!, cancel);
          socket = TunnelSocket(await routeLease.lease!.connectTo(host.address, host.port));
        } else if (host.proxy case final proxy?) {
          socket = await connectViaProxy(
            proxy,
            host.address,
            host.port,
            timeout: options.timeout,
            cancel: cancel,
            password: () async {
              final saved = host.transient ? null : await _secrets.read(host.proxyRef);
              if (saved != null) return saved;
              final answer = await prompts.secret(
                SecretRequest(
                  SecretKind.proxyPassword,
                  target: '${proxy.username}@${proxy.address}:${proxy.port}',
                  canRemember: !host.transient,
                ),
              );
              if (answer == null) return null;
              if (answer.remember) remember[host.proxyRef] = answer.value;
              return answer.value;
            },
          );
        } else {
          socket = await SSHSocket.connect(host.address, host.port, timeout: options.timeout);
        }
      } on Object catch (e) {
        routeLease.release();
        final via = route.length > 1
            ? ConnectStage.jump
            : host.proxy != null
            ? ConnectStage.proxy
            : null;
        if (e is ConnectError) {
          if (e.kind != ConnectFailure.network || e.stage != null || via == null) rethrow;
          throw ConnectError.at(ConnectFailure.network, via, e.detail);
        }
        throw ConnectError.at(ConnectFailure.network, connectStageOf(e, via ?? ConnectStage.socket), '$e');
      }
      if (cancel.isCancelled) {
        socket.destroy();
        routeLease.release();
        throw const ConnectError(ConnectFailure.cancelled);
      }

      Future<List<String>?> challenge(SSHUserInfoRequest req) async {
        final answers = <String>[];
        for (final p in req.prompts) {
          // Servers with password login disabled often ask for the password this way.
          if (!p.echo && p.promptText.toLowerCase().contains('password')) {
            if (!passwordUsed) {
              final value = await password();
              if (value != null) {
                answers.add(value);
                continue;
              }
              if (cancelled) return null;
            } else if (prompts is AuthRetryPrompts) {
              // The password just failed; skip bare challenge fallback so the auth retry dialog can offer a method
              // switch and "Remember".
              return null;
            }
          }
          final text = [req.instruction, p.promptText].where((s) => s.trim().isNotEmpty).join('\n');
          final a = await prompts.secret(
            SecretRequest(SecretKind.challenge, text: text, echo: p.echo, target: host.target),
          );
          if (a == null) {
            cancelled = true;
            return null;
          }
          answers.add(p.echo ? a.value.reveal() : a.value.use());
        }
        return answers;
      }

      final client = SSHClient(
        socket,
        username: host.username,
        algorithms: host.legacy ? _legacyAlgorithms : _algorithms,
        identities: identities,
        keepAliveInterval: options.keepAlive,
        onVerifyHostKey: (type, fp) async {
          final ok = await _trust.verify(host.address, host.port, type, utf8.decode(fp), prompts);
          rejected = !ok;
          return ok;
        },
        onPasswordRequest: password,
        onUserInfoRequest: policy.allowInteractive ? challenge : null,
        agentHandler: policy.forwardAgent ? ForwardedAgent(SystemAgent.locate()) : null,
      );
      cancel.whenCancelled.then((_) {
        client.close();
        socket.destroy();
        routeLease.release();
      }).ignore();
      try {
        await client.authenticated.timeout(const Duration(seconds: 120));
        if (cancel.isCancelled) throw const ConnectError(ConnectFailure.cancelled);
        for (final e in remember.entries) {
          await _secrets.remember(e.key, e.value);
        }
        if (rememberPolicy && !host.transient && !_samePolicy(policy, host.policy)) {
          await onSaveAuthPolicy?.call(host, policy);
        }
        return _SshTransport(client, routeLease.release);
      } on Object catch (e) {
        client.close();
        socket.destroy();
        routeLease.release();
        if (cancel.isCancelled) throw const ConnectError(ConnectFailure.cancelled);
        if (rejected) throw const ConnectError(ConnectFailure.hostKeyRejected);
        if (cancelled) throw const ConnectError(ConnectFailure.cancelled);
        if (e is SSHAuthFailError) {
          if (await askRetry()) continue;
          throw const ConnectError(ConnectFailure.auth);
        }
        // A handshake failure arrives as an aborted authentication; its reason says what went wrong.
        final cause = e is SSHAuthAbortError && e.reason != null ? '$e: ${e.reason}' : '$e';
        if (cause.contains('No matching ')) {
          throw ConnectError(ConnectFailure.algorithms, host.legacy ? '' : host.id.value);
        }
        throw ConnectError.at(ConnectFailure.network, connectStageOf(e, ConnectStage.handshake), cause);
      }
    }
  }

  /// The system agent's keys. Without a password to fall back on, an agent that is missing or holds no key fails
  /// here with a reason instead of as a bare authentication failure.
  Future<List<SSHIdentity>> _agentKeys(AuthPolicy policy) async {
    try {
      final agent = SystemAgent.locate();
      if (agent == null) throw const ConnectError(ConnectFailure.agent, 'SSH_AUTH_SOCK');
      final keys = await agent.identities();
      if (keys.isEmpty && !policy.usesPassword) throw const ConnectError(ConnectFailure.agent);
      return keys;
    } on ConnectError {
      rethrow;
    } on Object catch (e) {
      if (policy.usesPassword) return const [];
      throw ConnectError(ConnectFailure.agent, '$e');
    }
  }

  /// An imported key from the secure store, or else the key file; an imported key's passphrase is remembered
  /// with the key, so every host using it shares it.
  Future<List<SSHKeyPair>> _loadKey(
    Host host,
    AuthPolicy policy,
    ConnectPrompts prompts,
    Map<SecretRef, Secret> remember,
  ) async {
    final String pem;
    final SecretRef? passphraseRef;
    if (policy.keyId case final id?) {
      final key = _keyById(id);
      final stored = key == null ? null : await _secrets.read(key.privateRef);
      if (stored == null) throw const ConnectError(ConnectFailure.keyFile, 'key not found');
      pem = stored.reveal();
      passphraseRef = key!.passphraseRef;
    } else {
      var path = unquoteWindowsPath(policy.keyPath ?? '');
      if (path.startsWith('~')) {
        path = (Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '') + path.substring(1);
      }
      try {
        pem = await File(path).readAsString();
      } on Object catch (e) {
        throw ConnectError(ConnectFailure.keyFile, '$e');
      }
      passphraseRef = host.transient ? null : host.passphraseRef;
    }
    Secret? passphrase;
    final bool encrypted;
    try {
      encrypted = SSHKeyPair.isEncryptedPem(pem);
    } on Object catch (e) {
      throw ConnectError(ConnectFailure.keyFile, '$e');
    }
    if (encrypted) {
      passphrase = passphraseRef == null ? null : await _secrets.read(passphraseRef);
      if (passphrase == null) {
        final a = await prompts.secret(
          SecretRequest(SecretKind.passphrase, canRemember: passphraseRef != null, target: host.target),
        );
        if (a == null) throw const ConnectError(ConnectFailure.cancelled);
        passphrase = a.value;
        if (a.remember && passphraseRef != null) remember[passphraseRef] = a.value;
      }
    }
    try {
      return SSHKeyPair.fromPem(pem, passphrase?.use());
    } on Object catch (e) {
      throw ConnectError(ConnectFailure.keyFile, '$e');
    }
  }
}

/// OpenSSH's own cipher order. The library puts AES-GCM first, but its pure Dart GCM runs at well under 1 MB/s
/// on the UI isolate and froze the window during large transfers; ChaCha20-Poly1305 is about twenty times faster
/// (docs/MODULES.md §2).
const _ciphers = [
  SSHCipherType.chacha20poly1305,
  SSHCipherType.aes128ctr,
  SSHCipherType.aes256ctr,
  SSHCipherType.aes128gcm,
  SSHCipherType.aes256gcm,
];

const _algorithms = SSHAlgorithms(cipher: _ciphers);

final _legacyAlgorithms = SSHAlgorithms(
  kex: [...const SSHAlgorithms().kex, SSHKexType.dhGexSha1, SSHKexType.dh14Sha1, SSHKexType.dh1Sha1],
  hostkey: [...const SSHAlgorithms().hostkey, SSHHostkeyType.rsaSha1],
  cipher: [..._ciphers, SSHCipherType.aes128cbc, SSHCipherType.aes192cbc, SSHCipherType.aes256cbc],
  mac: [...const SSHAlgorithms().mac, SSHMacType.hmacSha1],
);

/// Classifies by exception type and the platform's fixed lookup/timeout wording; the message itself is not kept.
ConnectStage connectStageOf(Object error, ConnectStage fallback) {
  if (error is TimeoutException) return ConnectStage.timeout;
  if (error is HandshakeException || error is TlsException) return ConnectStage.tls;
  if (error is SocketException) {
    final text = error.message.toLowerCase();
    if (text.contains('host lookup') || text.contains('no address associated')) return ConnectStage.dns;
    if (text.contains('timed out')) return ConnectStage.timeout;
  }
  return fallback;
}
