import 'dart:async';
import 'dart:convert';

import '../../../foundation/cancellation.dart';
import '../../../foundation/diagnostics.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/ids.dart';
import '../../hosts/api.dart';
import '../domain/known_keys.dart';
import '../domain/prompts.dart';
import '../domain/transport.dart';
import 'route.dart';

/// Dials and authenticates one transport. [cancel] fires when nobody waits for it any more.
typedef Dial = Future<Transport> Function(Host host, ConnectPrompts prompts, CancellationToken cancel);

typedef RouteDial = Future<Transport> Function(List<Host> route, ConnectPrompts prompts, CancellationToken cancel);

enum LeasePurpose { terminal, files, forward, exec }

/// Owns every transport and shares one between users of the same host and login (docs/CONTRACTS.md §2,
/// docs/MODULES.md §2). Concurrent acquires join one dial; a transport without leases is parked for [park],
/// then closed.
class ConnectionManager {
  ConnectionManager(Dial dial, {this.park = const Duration(seconds: 60), this.securityRevision, this.diagnostics})
    : _dial = ((route, prompts, cancel) => dial(route.first, prompts, cancel)),
      _hostById = null;

  ConnectionManager.routed(
    this._dial,
    this._hostById, {
    this.park = const Duration(seconds: 60),
    this.securityRevision,
    this.diagnostics,
  });

  final RouteDial _dial;
  final Host? Function(HostId)? _hostById;
  final List<int> Function()? securityRevision;
  final DiagnosticLog? diagnostics;
  Duration park;
  final _pool = <String, _Entry>{};
  final _detached = <_Entry>{};
  final _connected = StreamController<HostId>.broadcast();
  var _closed = false;

  /// A freshly authenticated transport is available; reused leases do not emit another event.
  Stream<HostId> get connected => _connected.stream;

  /// What must match for two users to share a transport. Holds references, never secrets.
  static String keyOf(Host h) => jsonEncode([
    h.id.value,
    KnownKeys.endpoint(h.address, h.port),
    h.username,
    h.policy.toJson(),
    h.jumpHostId?.value,
    h.proxy?.toJson(),
    h.legacy,
  ]);

  /// Hosts that currently have a live or dialling transport.
  Set<Host> get hosts => {
    for (final e in [..._pool.values, ..._detached]) e.host,
  };

  /// One waiter cancelling only stops its own wait; the dial goes on while anyone else still waits.
  Future<TransportLease> acquire(
    Host host,
    ConnectPrompts prompts, {
    LeasePurpose purpose = LeasePurpose.terminal,
    CancellationToken? cancel,
  }) async =>
      acquireRoute(resolveRoute(_current(host), _hostById ?? (_) => null), prompts, purpose: purpose, cancel: cancel);

  /// A saved host is taken from the library as it is now, so a reconnect picks up edits and inherited settings;
  /// a connection that is already up keeps the configuration it was dialled with.
  Host _current(Host host) => host.transient ? host : (_hostById?.call(host.id) ?? host);

  /// Internal routing entry point: a snapshot already checked by resolveRoute.
  Future<TransportLease> acquireRoute(
    List<Host> route,
    ConnectPrompts prompts, {
    LeasePurpose purpose = LeasePurpose.forward,
    CancellationToken? cancel,
  }) async {
    if (_closed || (cancel?.isCancelled ?? false)) throw const ConnectError(ConnectFailure.cancelled);
    final key = _routeKey(route);
    var entry = _pool[key];
    if (entry != null && (entry.transport?.isClosed ?? false)) {
      _forget(entry);
      entry = null;
    }
    final reused = entry?.transport != null;
    entry ??= _start(key, route, prompts);
    entry.waiters++;
    entry.parkTimer?.cancel();
    try {
      final Transport transport;
      if (cancel == null) {
        transport = await entry.ready;
      } else {
        transport = await Future.any([
          entry.ready,
          cancel.whenCancelled.then<Transport>((_) => throw const ConnectError(ConnectFailure.cancelled)),
        ]);
      }
      if (transport.isClosed) throw const ConnectError(ConnectFailure.network, 'connection closed');
      final lease = TransportLease._(this, entry, transport, purpose, reused);
      entry.leases.add(lease);
      return lease;
    } finally {
      entry.waiters--;
      _idle(entry);
    }
  }

  /// Acquires a lease and opens a channel on it. A reused transport that cannot open one (gone stale, or out of
  /// channels) is set aside and a fresh one is dialled once; nothing has run on the server at that point.
  Future<(TransportLease, T)> open<T>(
    Host host,
    ConnectPrompts prompts,
    Future<T> Function(TransportLease lease) channel, {
    LeasePurpose purpose = LeasePurpose.terminal,
    CancellationToken? cancel,
    bool Function()? isAuthorized,
  }) async {
    for (var attempt = 0; ; attempt++) {
      if (isAuthorized?.call() == false) throw const ConnectError(ConnectFailure.cancelled);
      final lease = await acquire(host, prompts, purpose: purpose, cancel: cancel);
      if (isAuthorized?.call() == false) {
        lease.release();
        throw const ConnectError(ConnectFailure.cancelled);
      }
      try {
        return (lease, await channel(lease));
      } on Object catch (e) {
        final entry = lease._entry;
        lease.release();
        if (!lease.reused || attempt > 0) {
          throw e is ConnectError ? e : ConnectError(ConnectFailure.network, '$e');
        }
        _detach(entry);
      }
    }
  }

  /// Closes every transport to [host], with whatever runs on it.
  void disconnect(Host host) {
    for (final e in [..._pool.values, ..._detached]) {
      if (e.host.id == host.id) _close(e);
    }
  }

  void closeAll() {
    if (_closed) return;
    _closed = true;
    unawaited(_connected.close());
    for (final e in [..._pool.values, ..._detached]) {
      _close(e);
    }
  }

  String _routeKey(List<Host> route) =>
      jsonEncode([route.map(keyOf).toList(), securityRevision?.call() ?? const <int>[]]);

  bool _isCurrent(_Entry entry) {
    if (_closed) return false;
    try {
      final byId = _hostById;
      if (byId == null) return _routeKey(entry.route) == entry.key;
      final host = entry.host.transient ? entry.host : byId(entry.host.id);
      if (host == null) return false;
      return _routeKey(resolveRoute(host, byId)) == entry.key;
    } on Object {
      return false;
    }
  }

  _Entry _start(String key, List<Host> route, ConnectPrompts prompts) {
    final entry = _Entry(key, List.unmodifiable(route));
    final elapsed = Stopwatch()..start();
    final operation = DiagnosticLog.operation();
    diagnostics?.record(
      DiagnosticArea.connection,
      DiagnosticAction.dial,
      DiagnosticOutcome.started,
      operation: operation,
    );
    _pool[key] = entry;
    entry.ready = _dial(entry.route, prompts, entry.dialCancel).then((t) {
      if (entry.dialCancel.isCancelled || _closed) {
        t.close();
        throw const ConnectError(ConnectFailure.cancelled);
      }
      entry.transport = t;
      _connected.add(entry.host.id);
      final lifetime = Stopwatch()..start();
      // The only listener on the transport's done: a future cannot drop listeners, so each lease has its own.
      t.done
          .then<TransportEnd>(
            (_) => TransportEnd.closed,
            onError: (Object e) => e is TransportLost ? e.reason : TransportEnd.protocol,
          )
          .then((end) {
            diagnostics?.record(
              DiagnosticArea.connection,
              DiagnosticAction.disconnect,
              switch (end) {
                TransportEnd.closed => DiagnosticOutcome.succeeded,
                TransportEnd.network => DiagnosticOutcome.interrupted,
                TransportEnd.protocol => DiagnosticOutcome.failed,
              },
              elapsedMilliseconds: lifetime.elapsedMilliseconds,
              stage: end == TransportEnd.network ? DiagnosticStage.network : null,
              operation: operation,
            );
            _forget(entry);
            for (final lease in [...entry.leases]) {
              lease._markLost(end);
            }
          })
          .ignore();
      return t;
    });
    entry.ready.then(
      (_) => diagnostics?.record(
        DiagnosticArea.connection,
        DiagnosticAction.dial,
        DiagnosticOutcome.succeeded,
        elapsedMilliseconds: elapsed.elapsedMilliseconds,
        operation: operation,
      ),
      onError: (Object error) {
        diagnostics?.record(
          DiagnosticArea.connection,
          DiagnosticAction.dial,
          error is ConnectError && error.kind == ConnectFailure.cancelled
              ? DiagnosticOutcome.cancelled
              : DiagnosticOutcome.failed,
          elapsedMilliseconds: elapsed.elapsedMilliseconds,
          stage: diagnosticStageOf(error),
          operation: operation,
        );
        _forget(entry);
      },
    );
    return entry;
  }

  void _release(TransportLease lease) {
    lease._entry.leases.remove(lease);
    _idle(lease._entry);
  }

  /// Parks or closes a transport nobody uses; abandons a dial nobody waits for.
  void _idle(_Entry e) {
    if (e.waiters > 0 || e.leases.isNotEmpty) return;
    if (e.transport == null) {
      e.dialCancel.cancel();
      _forget(e);
    } else if (_closed || _detached.contains(e) || park == Duration.zero) {
      _close(e);
    } else {
      e.parkTimer?.cancel();
      e.parkTimer = Timer(park, () => _close(e));
    }
  }

  void _detach(_Entry e) {
    if (_pool[e.key] == e) _pool.remove(e.key);
    _detached.add(e);
    _idle(e);
  }

  void _close(_Entry e) {
    e.dialCancel.cancel();
    e.transport?.close();
    _forget(e);
  }

  void _forget(_Entry e) {
    e.parkTimer?.cancel();
    if (_pool[e.key] == e) _pool.remove(e.key);
    _detached.remove(e);
  }
}

class _Entry {
  _Entry(this.key, this.route)
    : identity = ConnectionIdentity(
        transportId: TransportId(newId()),
        hostId: route.first.id,
        configKey: key,
        username: route.first.username,
        address: route.first.address,
        port: route.first.port,
      );

  final String key;
  final List<Host> route;
  final ConnectionIdentity identity;
  Host get host => route.first;
  final dialCancel = CancellationToken();
  late final Future<Transport> ready;
  Transport? transport;
  final leases = <TransportLease>{};
  var waiters = 0;
  Timer? parkTimer;
}

/// A claim on a shared transport. Channels opened through it belong to the caller, who closes them before
/// [release]; releasing twice is harmless.
class TransportLease {
  TransportLease._(this._owner, this._entry, this._transport, this.purpose, this.reused);

  final ConnectionManager _owner;
  final _Entry _entry;
  final Transport _transport;
  final LeasePurpose purpose;

  /// The transport was already up when this lease was taken.
  final bool reused;
  var _released = false;
  final _lost = Completer<void>();

  Host get host => _entry.host;
  ConnectionIdentity get identity => _entry.identity;
  String? get serverVersion => _transport.serverVersion;

  /// Existing channels may keep their old transport; a new approved action must match today's route and policy.
  bool get isCurrent => !_released && !lost && _owner._isCurrent(_entry);

  /// Completes when the transport is lost. Listeners live and die with this lease, not with the shared transport,
  /// so what they capture (a closed terminal and its scrollback) is not kept alive by a long-lived connection.
  Future<void> get done => _lost.future;
  bool get lost => _transport.isClosed;

  /// Why the transport ended, once [done] has completed.
  TransportEnd? get end => _end;
  TransportEnd? _end;

  void _markLost(TransportEnd end) {
    if (_lost.isCompleted) return;
    _end = end;
    _lost.complete();
  }

  Future<ShellChannel> openShell({required int cols, required int rows, Map<String, String> environment = const {}}) =>
      _use().openShell(cols: cols, rows: rows, environment: environment);

  Future<ExecResult> exec(String command, {int limit = 1 << 20, Duration? timeout, CancellationToken? cancel}) =>
      _use().exec(command, limit: limit, timeout: timeout, cancel: cancel);

  Future<int?> execStreaming(
    String command, {
    required void Function(ExecChunk) onOutput,
    Duration? timeout,
    CancellationToken? cancel,
  }) {
    final transport = _use();
    if (transport is! StreamingTransport) throw UnsupportedError('streaming execution unsupported');
    return (transport as StreamingTransport).execStreaming(
      command,
      onOutput: onOutput,
      timeout: timeout,
      cancel: cancel,
    );
  }

  /// The caller closes the file system before releasing the lease.
  Future<FileSystem> openFiles() => _use().openFiles();

  Future<Tunnel> connectTo(String host, int port) => _use().connectTo(host, port);

  Future<RemoteListener> listen(String host, int port) => _use().listen(host, port);

  void release() {
    if (_released) return;
    _released = true;
    _owner._release(this);
  }

  Transport _use() {
    if (_released) throw StateError('lease already released');
    return _transport;
  }
}

/// The log's stage for a connection failure; null when it was cancelled or is not a [ConnectError].
DiagnosticStage? diagnosticStageOf(Object error) {
  if (error is! ConnectError) return null;
  return switch (error.kind) {
    ConnectFailure.cancelled => null,
    ConnectFailure.route => DiagnosticStage.route,
    ConnectFailure.hostKeyRejected => DiagnosticStage.hostKey,
    ConnectFailure.auth => error.detail == proxyAuthDetail ? DiagnosticStage.proxy : DiagnosticStage.auth,
    ConnectFailure.keyFile => DiagnosticStage.keyFile,
    ConnectFailure.agent => DiagnosticStage.agent,
    ConnectFailure.algorithms => DiagnosticStage.algorithms,
    ConnectFailure.network => switch (error.stage) {
      ConnectStage.dns => DiagnosticStage.dns,
      ConnectStage.socket => DiagnosticStage.socket,
      ConnectStage.proxy => DiagnosticStage.proxy,
      ConnectStage.jump => DiagnosticStage.jump,
      ConnectStage.timeout => DiagnosticStage.timeout,
      ConnectStage.tls => DiagnosticStage.tls,
      ConnectStage.handshake || null => DiagnosticStage.handshake,
    },
  };
}
