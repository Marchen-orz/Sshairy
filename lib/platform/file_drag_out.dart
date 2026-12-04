import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// One entry exposed to Windows Explorer via `CFSTR_FILEDESCRIPTORW` / `CFSTR_FILECONTENTS`.
class FileDragOutItem {
  const FileDragOutItem({
    required this.relativePath,
    required this.isDir,
    this.size,
    this.modifiedMs,
  });

  /// Windows-style relative path using `\` separators (length < 260).
  final String relativePath;
  final bool isDir;
  final int? size;
  final int? modifiedMs;

  Map<String, Object?> toWire() => {
    'path': relativePath,
    'isDir': isDir,
    if (size != null) 'size': size,
    if (modifiedMs != null) 'modifiedMs': modifiedMs,
  };
}

enum FileDragOutOutcome { copied, cancelled, internal }

class FileDragOutResult {
  const FileDragOutResult(this.outcome, {this.clientPhysicalPosition});

  final FileDragOutOutcome outcome;

  /// Physical client coordinates inside the Flutter content HWND when [outcome] is [FileDragOutOutcome.internal].
  final Offset? clientPhysicalPosition;
}

/// Supplies file byte streams on demand after a virtual drag-out is dropped on an external target.
abstract interface class FileDragOutStreamSource {
  Stream<Uint8List> open(int index);
  void dispose();
}

class _ActiveStream {
  _ActiveStream(this.iterator);
  final StreamIterator<Uint8List> iterator;
  Uint8List _leftover = Uint8List(0);
  var _offset = 0;
  var _closed = false;

  Future<Uint8List> read(int maxBytes) async {
    if (_closed) return Uint8List(0);
    if (_offset < _leftover.length) {
      return _take(maxBytes);
    }
    while (await iterator.moveNext()) {
      if (_closed) return Uint8List(0);
      final chunk = iterator.current;
      if (chunk.isEmpty) continue;
      _leftover = chunk;
      _offset = 0;
      return _take(maxBytes);
    }
    return Uint8List(0);
  }

  Uint8List _take(int maxBytes) {
    final avail = _leftover.length - _offset;
    final count = avail <= maxBytes ? avail : maxBytes;
    final slice = _offset == 0 && count == _leftover.length
        ? _leftover
        : Uint8List.sublistView(_leftover, _offset, _offset + count);
    _offset += count;
    if (_offset >= _leftover.length) {
      _leftover = Uint8List(0);
      _offset = 0;
    }
    return slice;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _leftover = Uint8List(0);
    _offset = 0;
    try {
      await iterator.cancel();
    } on Object {
      // Ignore late stream cancellation errors after the target has closed the handle.
    }
  }
}

class _VirtualSession {
  _VirtualSession(this.source);
  final FileDragOutStreamSource source;
  final streams = <int, _ActiveStream>{};
  var _disposed = false;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final stream in streams.values.toList()) {
      unawaited(stream.close());
    }
    streams.clear();
    source.dispose();
  }
}

/// Bridges Flutter file list drags to native Windows OLE drag-out (`CF_HDROP` for local items and virtual
/// `CFSTR_FILEDESCRIPTORW`/`CFSTR_FILECONTENTS` streams for remote items). Elsewhere [supported] is false.
class FileDragOut {
  FileDragOut({MethodChannel? channel, bool? supported})
    : _channel = channel ?? const MethodChannel('sshairy/file_drag_out'),
      supported = supported ?? Platform.isWindows;

  static final instance = FileDragOut();

  final MethodChannel _channel;
  final bool supported;
  final _sessions = <int, _VirtualSession>{};
  var _handlerInstalled = false;
  var _nextSessionId = 0;

  void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_handleCall);
  }

  Future<Object?> _handleCall(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return null;
    final sessionId = (args['sessionId'] as num?)?.toInt();
    if (sessionId == null) return null;
    switch (call.method) {
      case 'openStream':
        final streamId = (args['streamId'] as num?)?.toInt();
        final index = (args['index'] as num?)?.toInt();
        if (streamId == null || index == null) return null;
        final session = _sessions[sessionId];
        if (session == null) {
          unawaited(_reportError(sessionId, streamId));
          return null;
        }
        try {
          session.streams[streamId] = _ActiveStream(StreamIterator(session.source.open(index)));
        } on Object {
          unawaited(_reportError(sessionId, streamId));
        }
        return null;
      case 'readStream':
        final streamId = (args['streamId'] as num?)?.toInt();
        final maxBytes = (args['maxBytes'] as num?)?.toInt() ?? 65536;
        if (streamId == null) return null;
        unawaited(_pumpRead(sessionId, streamId, maxBytes));
        return null;
      case 'closeStream':
        final streamId = (args['streamId'] as num?)?.toInt();
        if (streamId == null) return null;
        final stream = _sessions[sessionId]?.streams.remove(streamId);
        if (stream != null) unawaited(stream.close());
        return null;
      case 'endSession':
        _sessions.remove(sessionId)?.dispose();
        return null;
      default:
        return null;
    }
  }

  Future<void> _pumpRead(int sessionId, int streamId, int maxBytes) async {
    final stream = _sessions[sessionId]?.streams[streamId];
    if (stream == null) {
      await _reportError(sessionId, streamId);
      return;
    }
    try {
      final chunk = await stream.read(maxBytes.clamp(1, 262144));
      await _channel.invokeMethod<void>('streamChunk', {
        'sessionId': sessionId,
        'streamId': streamId,
        'bytes': chunk,
      });
    } on Object {
      await _reportError(sessionId, streamId);
    }
  }

  Future<void> _reportError(int sessionId, int streamId) async {
    try {
      await _channel.invokeMethod<void>('streamError', {'sessionId': sessionId, 'streamId': streamId});
    } on Object {
      // Ignore if the channel is shutting down.
    }
  }

  FileDragOutResult _parseResult(Object? raw) {
    if (raw is! Map) return const FileDragOutResult(FileDragOutOutcome.cancelled);
    return switch (raw['outcome']) {
      'copied' => const FileDragOutResult(FileDragOutOutcome.copied),
      'internal' => FileDragOutResult(
        FileDragOutOutcome.internal,
        clientPhysicalPosition: Offset(
          (raw['x'] as num?)?.toDouble() ?? 0,
          (raw['y'] as num?)?.toDouble() ?? 0,
        ),
      ),
      _ => const FileDragOutResult(FileDragOutOutcome.cancelled),
    };
  }

  Future<FileDragOutResult> startLocal(List<String> paths) async {
    if (!supported || paths.isEmpty) return const FileDragOutResult(FileDragOutOutcome.cancelled);
    _ensureHandler();
    try {
      final raw = await _channel.invokeMethod<Object?>('startLocal', {'paths': paths});
      return _parseResult(raw);
    } on MissingPluginException {
      return const FileDragOutResult(FileDragOutOutcome.cancelled);
    } on PlatformException {
      return const FileDragOutResult(FileDragOutOutcome.cancelled);
    }
  }

  /// Starts a virtual drag-out session. Ownership of [source] passes to this method, which calls [source.dispose]
  /// once the native drag and any async Explorer copy have ended.
  Future<FileDragOutResult> startVirtual(List<FileDragOutItem> items, FileDragOutStreamSource source) async {
    if (!supported || items.isEmpty) {
      source.dispose();
      return const FileDragOutResult(FileDragOutOutcome.cancelled);
    }
    _ensureHandler();
    final sessionId = ++_nextSessionId;
    final session = _VirtualSession(source);
    _sessions[sessionId] = session;
    try {
      final raw = await _channel.invokeMethod<Object?>('startVirtual', {
        'sessionId': sessionId,
        'items': [for (final item in items) item.toWire()],
      });
      final created = raw is Map && raw['sessionCreated'] == true;
      if (!created) _sessions.remove(sessionId)?.dispose();
      return _parseResult(raw);
    } on MissingPluginException {
      _sessions.remove(sessionId)?.dispose();
      return const FileDragOutResult(FileDragOutOutcome.cancelled);
    } on PlatformException {
      _sessions.remove(sessionId)?.dispose();
      return const FileDragOutResult(FileDragOutOutcome.cancelled);
    }
  }
}
