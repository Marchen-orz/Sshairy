import 'dart:async';
import 'dart:typed_data';

import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/ids.dart';

/// Why a transport ended, as far as this side can tell.
enum TransportEnd { closed, network, protocol }

/// [Transport.done] fails with this unless the connection was closed cleanly.
final class TransportLost implements Exception {
  const TransportLost(this.reason);
  final TransportEnd reason;
}

/// One authenticated SSH connection. Callers reach it only through a lease (docs/CONTRACTS.md §2).
abstract interface class Transport {
  /// Completes when the connection is gone, whoever closed it; fails with [TransportLost] when it broke.
  Future<void> get done;
  bool get isClosed;

  /// The server's identification line from the pre-auth exchange, e.g. `SSH-2.0-OpenSSH_9.6p1 Ubuntu-3`.
  String? get serverVersion;

  /// [environment] goes with the pty request; a server that refuses it gets the shell without it.
  Future<ShellChannel> openShell({required int cols, required int rows, Map<String, String> environment});

  /// An SFTP channel of its own; closing it leaves the transport and its other channels alone.
  Future<FileSystem> openFiles();

  /// Collects at most [limit] bytes of each stream; cancellation and [timeout] close only this execution.
  Future<ExecResult> exec(String command, {int limit, Duration? timeout, CancellationToken? cancel});

  /// A TCP connection from the server to [host]:[port] (direct-tcpip): local and dynamic forwards, jump hops.
  Future<Tunnel> connectTo(String host, int port);

  /// Asks the server to listen on [host]:[port] and hand each connection over (tcpip-forward); port 0 lets the
  /// server pick. Throws [ConnectError] when the server refuses.
  Future<RemoteListener> listen(String host, int port);

  void close();
}

/// Optional transport support: delivers real channel bytes synchronously without retaining an output queue.
abstract interface class StreamingTransport {
  Future<int?> execStreaming(
    String command, {
    required void Function(ExecChunk) onOutput,
    Duration? timeout,
    CancellationToken? cancel,
  });
}

enum ExecStream { stdout, stderr }

final class ExecChunk {
  const ExecChunk(this.stream, this.bytes);

  final ExecStream stream;
  final Uint8List bytes;
}

/// An approval binds the authenticated transport and the complete route/security snapshot it was dialled with.
final class ConnectionIdentity {
  const ConnectionIdentity({
    required this.transportId,
    required this.hostId,
    required this.configKey,
    required this.username,
    required this.address,
    required this.port,
  });

  final TransportId transportId;
  final HostId hostId;
  final String configKey, username, address;
  final int port;

  @override
  bool operator ==(Object other) =>
      other is ConnectionIdentity && transportId == other.transportId && configKey == other.configKey;

  @override
  int get hashCode => Object.hash(transportId, configKey);

  @override
  String toString() => 'ConnectionIdentity(${transportId.value})';
}

abstract interface class ShellChannel {
  Stream<Uint8List> get stdout;
  Stream<Uint8List> get stderr;
  Future<void> get done;
  void write(Uint8List data);
  void resize(int cols, int rows);

  /// Ends the channel in both directions at once, so the server hangs up the shell. Closing only our side would
  /// leave a login shell running (a pty does not end on EOF) and the channel registered until the connection ends.
  void close();
}

/// Optional shell support, present when the server refused the shell's environment: finds its process instead.
abstract interface class UnmarkedShell {
  /// The login shell's process id on the server; null when it cannot be told apart from others.
  Future<int?> processId({Duration? timeout, CancellationToken? cancel});
}

/// A byte stream carried in an SSH channel.
abstract interface class Tunnel {
  Stream<Uint8List> get stream;
  StreamSink<List<int>> get sink;
  Future<void> get done;

  /// Ends our side; data still in flight from the other side may arrive.
  Future<void> close();
  Future<void> flush();
  void destroy();
}

/// A port the server listens on for us.
abstract interface class RemoteListener {
  /// The port the server bound, which differs from the request when that was 0.
  int get port;
  Stream<Tunnel> get connections;

  /// True once the server confirmed it stopped listening; false when it refused or the connection is gone, so
  /// the port may still be open.
  Future<bool> close();
}

enum ExecFailure { cancelled, timedOut }

class ExecError implements Exception {
  const ExecError(this.kind);

  final ExecFailure kind;

  @override
  String toString() => 'ExecError(${kind.name})';
}

class ExecResult {
  const ExecResult(this.stdout, this.stderr, this.exitCode, {this.truncated = false});

  final Uint8List stdout, stderr;

  /// Null when the server sent no exit status, which is not the same as success.
  final int? exitCode;
  final bool truncated;
}
