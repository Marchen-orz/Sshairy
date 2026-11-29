import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:zmodem/zmodem.dart';

import '../domain/zmodem.dart';
import 'zmodem_files.dart';

/// Splits ZMODEM frames out of one shell's stdout before UTF-8 decoding and drives the peer
/// (docs/MODULES.md §3). Third-party protocol state stays in this adapter.
class ZModemBridge {
  ZModemBridge({required this.write, required this.files, required this.onTransfer});

  final void Function(Uint8List bytes) write;
  final ZModemFiles files;
  final void Function(ZModemTransfer transfer) onTransfer;

  static const _senderInit = [0x2a, 0x2a, 0x18, 0x42, 0x30, 0x30];
  static const _receiverInit = [0x2a, 0x2a, 0x18, 0x42, 0x30, 0x31];
  static const _handshakePrefix = [0x2a, 0x2a, 0x18, 0x42, 0x30];
  static final _abort = Uint8List.fromList([...List.filled(8, 0x18), ...List.filled(8, 0x08)]);
  static const _reportGap = Duration(milliseconds: 120);

  final _in = _HexHeaderTerminators();
  final _out = _HexHeaderTerminators();
  final _detectTail = <int>[];
  final _plain = BytesBuilder();
  final _display = BytesBuilder();
  final _heldInput = BytesBuilder();

  ZModemCore? _core;
  var _blocked = false;
  var _aborting = false;
  var _postSession = false;
  final _postHold = <int>[];
  var _disposed = false;
  Timer? _detachTimer;
  DateTime _reportedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _dialogs = Future.value();
  ZModemTransfer? _lastTransfer;

  _Receive? _receive;
  List<ZModemUpload>? _uploads;
  var _uploadIndex = 0;
  StreamSubscription<Uint8List>? _sending;
  var _sent = 0;
  var _prompting = false;

  /// True while protocol bytes must not reach the keyboard or the terminal.
  bool get active => _core != null;

  /// Display bytes for one raw stdout slice; empty means the slice was protocol only.
  Uint8List intercept(Uint8List bytes) {
    if (_disposed) return bytes;
    _display.clear();
    if (_core == null) {
      _detect(bytes);
    } else if (_blocked) {
      _heldInput.add(bytes);
    } else {
      _feed(bytes);
    }
    return _trimSession(_display.takeBytes());
  }

  /// Flushes bytes held back for handshake detection when the shell's stdout ends.
  Uint8List finish() {
    final tail = Uint8List.fromList(_detectTail);
    _detectTail.clear();
    final held = Uint8List.fromList(_postHold);
    _postHold.clear();
    final pending = _plain.takeBytes();
    _detach();
    return Uint8List.fromList([...tail, ...pending, ...held]);
  }

  /// Aborts the active session; the peer receives the same CAN sequence as the unsupported fallback.
  void cancel() {
    final receive = _receive;
    _receive = null;
    receive?.discard();
    if (_core == null) {
      _reportFinal(ZModemStatus.cancelled);
      return;
    }
    _abortSession(cancelled: true);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _detachTimer?.cancel();
    _detachTimer = null;
    _receive?.discard();
    _receive = null;
    _detach();
  }

  void _detect(Uint8List bytes) {
    _detectTail.addAll(bytes);
    final combined = Uint8List.fromList(_detectTail);
    _detectTail.clear();
    final start = _indexOfHandshake(combined);
    if (start == null) {
      final hold = _partialHandshake(combined);
      if (hold > 0) _detectTail.addAll(combined.sublist(combined.length - hold));
      _display.add(combined.sublist(0, combined.length - hold));
      return;
    }
    _display.add(combined.sublist(0, start));
    _core = ZModemCore(onPlainText: _plain.addByte);
    _plain.clear();
    _in.reset();
    _out.reset();
    _aborting = false;
    _feed(Uint8List.sublistView(combined, start));
  }

  void _feed(Uint8List bytes) {
    final core = _core;
    if (core == null) return;
    final normalized = _in.convert(bytes);
    if (normalized.isEmpty) return;
    try {
      for (final event in core.receive(normalized)) {
        if (_core == null) break;
        _handle(event);
      }
    } on Object {
      if (_core != null && !_aborting) _abortSession(failed: true);
    }
    if (_core != null && !_aborting) _flush();
    final text = _plain.takeBytes();
    if (text.isNotEmpty) _display.add(text);
  }

  void _handle(ZModemEvent event) {
    if (_aborting) return;
    switch (event) {
      case ZFileOfferedEvent(:final fileInfo):
        _onOffer(fileInfo);
      case ZFileDataEvent(:final data):
        _onData(data);
      case ZFileEndEvent():
        _onFileEnd();
      case ZSessionFinishedEvent():
        _flush();
        _postSession = true;
        _detach();
      case ZReadyToSendEvent():
        _onReadyToSend();
      case ZFileAcceptedEvent(:final offset):
        _sendFile(offset);
      case ZFileSkippedEvent():
        _reportFinal(ZModemStatus.cancelled);
        _offerNext();
    }
  }

  void _flush() {
    final core = _core;
    if (core == null) return;
    final data = _out.convert(core.dataToSend());
    if (data.isEmpty) return;
    try {
      write(data);
    } on Object {
      _detach();
    }
  }

  // Downloads: accept at once so the peer never waits for a local dialog, then hand the file to
  // the user's chosen path when both the bytes and the answer are ready.

  void _onOffer(ZModemFileInfo info) {
    final core = _core;
    if (core == null) return;
    final receive = _Receive(info);
    _receive = receive;
    core.acceptFile(0);
    _flush();
    _report(receive.transfer(ZModemStatus.running));
    receive.prepared = _prepare(receive);
    unawaited(_ask(receive));
  }

  Future<void> _prepare(_Receive receive) async {
    try {
      await receive.prepare();
    } on Object {
      if (_disposed) return;
      receive.discard();
      if (identical(_receive, receive)) _receive = null;
      _abortSession(failed: true);
    }
  }

  Future<void> _ask(_Receive receive) async {
    String? path;
    try {
      path = await _serial(() => files.saveLocation(receive.name));
    } on Object {
      path = null;
    }
    if (_disposed || receive.discarded) return;
    if (path == null) {
      receive.discard();
      if (identical(_receive, receive)) _receive = null;
      if (_core != null) {
        _abortSession(cancelled: true);
      } else {
        _report(receive.transfer(ZModemStatus.cancelled));
      }
      return;
    }
    receive.destination = path;
    if (receive.ended) await _finish(receive);
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _dialogs.then((_) => action());
    _dialogs = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  void _onData(List<int> data) {
    final receive = _receive;
    if (receive == null) return;
    receive.add(Uint8List.fromList(data));
    _report(receive.transfer(ZModemStatus.running));
  }

  void _onFileEnd() {
    final receive = _receive;
    _receive = null;
    if (receive == null) return;
    receive.end();
    if (receive.destination != null) unawaited(_finish(receive));
  }

  Future<void> _finish(_Receive receive) async {
    final path = receive.destination;
    if (path == null || receive.discarded || receive.finalized) return;
    receive.finalized = true;
    try {
      await receive.prepared;
      await receive.close();
      final saved = await receive.moveTo(path);
      if (!_disposed) _report(receive.transfer(ZModemStatus.completed, path: saved));
    } on Object {
      receive.discard();
      if (!_disposed) _report(receive.transfer(ZModemStatus.failed));
    }
  }

  // Uploads: the remote `rz` asks, the picker supplies files, and each offer streams from disk.

  void _onReadyToSend() {
    if (_prompting || _sending != null) return;
    final uploads = _uploads;
    if (uploads != null) {
      _offerNext();
      return;
    }
    _prompting = true;
    unawaited(_prompt());
  }

  Future<void> _prompt() async {
    List<ZModemUpload> picked;
    try {
      picked = await files.pickUploads();
    } on Object {
      picked = const [];
    }
    _prompting = false;
    if (_disposed || _core == null) return;
    if (picked.isEmpty) {
      _abortSession(cancelled: true);
      return;
    }
    _uploads = picked;
    _uploadIndex = 0;
    _offerNext();
  }

  void _offerNext() {
    final core = _core;
    final uploads = _uploads;
    if (core == null || uploads == null) return;
    if (_uploadIndex >= uploads.length) {
      core.finishSession();
      _flush();
      return;
    }
    final upload = uploads[_uploadIndex];
    core.offerFile(
      ZModemFileInfo(
        pathname: upload.name,
        length: upload.length,
        mode: '100644',
        filesRemaining: uploads.length - _uploadIndex,
        bytesRemaining: uploads.skip(_uploadIndex).fold<int>(0, (total, file) => total + (file.length ?? 0)),
      ),
    );
    _flush();
    _sent = 0;
    _report(
      ZModemTransfer(
        name: upload.name,
        direction: ZModemDirection.upload,
        status: ZModemStatus.running,
        total: upload.length,
      ),
    );
  }

  void _sendFile(int offset) {
    final core = _core;
    final uploads = _uploads;
    if (core == null || uploads == null || _uploadIndex >= uploads.length) return;
    final upload = uploads[_uploadIndex];
    _sent = 0;
    _blocked = true;
    final transfer = ZModemTransfer(
      name: upload.name,
      direction: ZModemDirection.upload,
      status: ZModemStatus.running,
      total: upload.length,
    );
    try {
      _sending = upload
          .openRead(offset)
          .listen(
            (chunk) {
              if (_core == null) return;
              try {
                core.sendFileData(Uint8List.fromList(chunk));
              } on Object {
                _abortSession(failed: true);
                return;
              }
              _sent += chunk.length;
              _flush();
              _report(transfer.copyWith(done: offset + _sent));
            },
            onError: (Object _) => _abortSession(failed: true),
            onDone: () {
              _sending = null;
              if (_core == null) return;
              try {
                core.finishSending(offset + _sent);
              } on Object {
                _abortSession(failed: true);
                return;
              }
              _flush();
              _report(transfer.copyWith(status: ZModemStatus.completed, done: offset + _sent));
              _uploadIndex++;
              _blocked = false;
              _drainHeld();
            },
            cancelOnError: true,
          );
    } on Object {
      _abortSession(failed: true);
    }
  }

  void _stopSending() {
    unawaited(_sending?.cancel());
    _sending = null;
    _uploads = null;
    _uploadIndex = 0;
    _prompting = false;
    _blocked = false;
    _heldInput.clear();
  }

  void _drainHeld() {
    final held = _heldInput.takeBytes();
    if (held.isNotEmpty) _feed(held);
  }

  void _abortSession({bool cancelled = false, bool failed = false}) {
    if (_core == null || _aborting) return;
    _aborting = true;
    final receive = _receive;
    _receive = null;
    receive?.discard();
    try {
      write(_abort);
    } on Object {
      // The shell is gone; the session is over anyway.
    }
    _stopSending();
    _reportFinal(failed ? ZModemStatus.failed : ZModemStatus.cancelled);
    _detachTimer?.cancel();
    _detachTimer = Timer(const Duration(seconds: 2), _detach);
  }

  void _reportFinal(ZModemStatus status) {
    final transfer = _lastTransfer;
    if (transfer == null || !transfer.running) return;
    _reportedAt = DateTime.now();
    onTransfer(transfer.copyWith(status: status));
  }

  void _report(ZModemTransfer transfer) {
    _lastTransfer = transfer;
    final now = DateTime.now();
    if (transfer.running && now.difference(_reportedAt) < _reportGap) return;
    _reportedAt = now;
    onTransfer(transfer);
  }

  void _detach() {
    _detachTimer?.cancel();
    _detachTimer = null;
    _core = null;
    _aborting = false;
    _blocked = false;
    _in.reset();
    _out.reset();
    _heldInput.clear();
    _stopSending();
  }

  /// lrzsz ends a clean session with `OO`; drop it even when it arrives after the session bytes.
  Uint8List _trimSession(Uint8List text) {
    if (!_postSession) return text;
    final bytes = <int>[..._postHold, ...text];
    _postHold.clear();
    if (bytes.isEmpty) return text;
    if (bytes[0] != 0x4f) {
      _postSession = false;
      return Uint8List.fromList(bytes);
    }
    if (bytes.length == 1) {
      _postHold.add(0x4f);
      return Uint8List(0);
    }
    if (bytes[1] != 0x4f) {
      _postSession = false;
      return Uint8List.fromList(bytes);
    }
    _postSession = false;
    return Uint8List.fromList(bytes.sublist(2));
  }

  static int? _indexOfHandshake(List<int> bytes) {
    for (var i = 0; i + _senderInit.length <= bytes.length; i++) {
      if (_matches(bytes, i, _senderInit) || _matches(bytes, i, _receiverInit)) return i;
    }
    return null;
  }

  static int _partialHandshake(List<int> bytes) {
    for (var length = _handshakePrefix.length; length > 0; length--) {
      if (bytes.length < length) continue;
      if (_matches(bytes, bytes.length - length, _handshakePrefix.sublist(0, length))) return length;
    }
    return 0;
  }

  static bool _matches(List<int> bytes, int at, List<int> pattern) {
    for (var i = 0; i < pattern.length; i++) {
      if (bytes[at + i] != pattern[i]) return false;
    }
    return true;
  }
}

/// The zmodem package encodes hex headers with `\r\n` but parses only lrzsz's `\r\x8a`; normalise
/// both directions so either peer works (docs/DEPENDENCIES.md).
class _HexHeaderTerminators {
  static const _prefix = [0x2a, 0x2a, 0x18, 0x42];
  static const _headerBytes = 4 + 14;
  final _pending = <int>[];

  void reset() => _pending.clear();

  Uint8List convert(Uint8List input) {
    final bytes = [..._pending, ...input];
    _pending.clear();
    final out = BytesBuilder();
    var i = 0;
    while (i < bytes.length) {
      final start = _findPrefix(bytes, i);
      if (start < 0) {
        final hold = _partialPrefix(bytes, i);
        out.add(bytes.sublist(i, bytes.length - hold));
        _pending.addAll(bytes.sublist(bytes.length - hold));
        break;
      }
      out.add(bytes.sublist(i, start));
      final after = start + _headerBytes;
      if (bytes.length <= after) {
        _pending.addAll(bytes.sublist(start));
        break;
      }
      if (bytes[after] == 0x0d) {
        if (bytes.length <= after + 1) {
          _pending.addAll(bytes.sublist(start));
          break;
        }
        out.add(bytes.sublist(start, after));
        out.addByte(0x0d);
        out.addByte(bytes[after + 1] == 0x0a ? 0x8a : bytes[after + 1]);
        i = after + 2;
      } else {
        out.add(bytes.sublist(start, after));
        out.addByte(bytes[after] == 0x0a ? 0x8a : bytes[after]);
        i = after + 1;
      }
    }
    return out.takeBytes();
  }

  static int _findPrefix(List<int> bytes, int from) {
    for (var i = from; i + _prefix.length <= bytes.length; i++) {
      var match = true;
      for (var j = 0; j < _prefix.length; j++) {
        if (bytes[i + j] != _prefix[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }

  static int _partialPrefix(List<int> bytes, int from) {
    for (var length = _prefix.length - 1; length > 0; length--) {
      if (bytes.length - length < from) continue;
      var match = true;
      for (var j = 0; j < length; j++) {
        if (bytes[bytes.length - length + j] != _prefix[j]) {
          match = false;
          break;
        }
      }
      if (match) return length;
    }
    return 0;
  }
}

/// One file offered by a remote `sz`.
class _Receive {
  _Receive(this.info) : name = zmodemFileName(info.pathname);

  final ZModemFileInfo info;
  final String name;
  String? destination;
  Future<void> prepared = Future.value();
  var ended = false;
  var finalized = false;
  var discarded = false;
  var _received = 0;
  File? _temporary;
  Directory? _directory;
  IOSink? _sink;
  final _buffered = BytesBuilder();

  ZModemTransfer transfer(ZModemStatus status, {String? path}) => ZModemTransfer(
    name: name,
    direction: ZModemDirection.download,
    status: status,
    total: info.length,
    done: _received,
    path: path,
  );

  Future<void> prepare() async {
    if (discarded) return;
    final directory = await Directory.systemTemp.createTemp('sshairy-zmodem-');
    _directory = directory;
    final file = File('${directory.path}${Platform.pathSeparator}$name');
    _temporary = file;
    final sink = file.openWrite();
    _sink = sink;
    if (_buffered.isNotEmpty) sink.add(_buffered.takeBytes());
  }

  void add(Uint8List data) {
    if (discarded || ended) return;
    _received += data.length;
    final sink = _sink;
    if (sink == null) {
      _buffered.add(data);
    } else {
      sink.add(data);
    }
  }

  void end() => ended = true;

  Future<void> close() async {
    final sink = _sink;
    _sink = null;
    if (sink != null) await sink.close();
  }

  Future<String> moveTo(String path) async {
    final temporary = _temporary;
    if (temporary == null) throw StateError('No temporary file');
    final target = File(path);
    await target.parent.create(recursive: true);
    try {
      if (await target.exists()) await target.delete();
      await temporary.rename(path);
    } on FileSystemException {
      await temporary.copy(path);
      await temporary.delete();
    }
    await _cleanup();
    return path;
  }

  void discard() {
    if (discarded) return;
    discarded = true;
    final sink = _sink;
    _sink = null;
    unawaited(sink?.close().catchError((Object _) {}));
    unawaited(_cleanup());
  }

  Future<void> _cleanup() async {
    try {
      await _directory?.delete(recursive: true);
    } on Object {
      // Best effort: the file was already handed to the user.
    }
    _directory = null;
    _temporary = null;
  }
}
