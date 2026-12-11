import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

final auditLogProvider = Provider<AuditLog>((_) => AuditLog.disabled());

final _id = RegExp(r'^[A-Za-z0-9_.:\-]{1,128}$');
final _capability = RegExp(r'^[A-Za-z][A-Za-z0-9_.]{0,95}$');
final _code = RegExp(r'^[A-Za-z][A-Za-z0-9_.]{0,63}$');
final _fileName = RegExp(r'^audit-(\d{8})\.jsonl$');

/// One AI or MCP capability call: identifiers and codes only, never arguments, commands, paths or output.
class AuditRecord {
  AuditRecord({
    required this.time,
    required this.origin,
    required this.capability,
    required this.version,
    required this.operation,
    required this.hosts,
    required this.approved,
    required String result,
    this.dropped = 0,
  }) : result = _code.hasMatch(result) ? result : 'error';

  final DateTime time;

  /// `agent` or `externalAgent`.
  final String origin;
  final String capability;
  final int version;
  final String operation;
  final List<String> hosts;
  final bool approved;

  /// `ok` or a stable error code.
  final String result;
  final int dropped;

  Map<String, Object> toJson() => {
    'time': time.toUtc().toIso8601String(),
    'origin': origin,
    'capability': capability,
    'version': version,
    'op': operation,
    if (hosts.isNotEmpty) 'hosts': hosts,
    'decision': approved ? 'approved' : 'refused',
    'result': result,
    if (dropped > 0) 'dropped': dropped,
  };

  static AuditRecord? parse(String line) {
    try {
      final value = jsonDecode(line);
      const keys = {'time', 'origin', 'capability', 'version', 'op', 'hosts', 'decision', 'result', 'dropped'};
      if (value is! Map<String, dynamic> || value.keys.any((key) => !keys.contains(key))) return null;
      final time = value['time'] is String ? DateTime.tryParse(value['time'] as String) : null;
      final hosts = value['hosts'] ?? const [];
      final version = value['version'], dropped = value['dropped'] ?? 0;
      if (time == null ||
          !const {'agent', 'externalAgent'}.contains(value['origin']) ||
          value['capability'] is! String ||
          !_capability.hasMatch(value['capability'] as String) ||
          version is! int ||
          version < 1 ||
          value['op'] is! String ||
          !_id.hasMatch(value['op'] as String) ||
          hosts is! List ||
          hosts.length > 4 ||
          hosts.any((host) => host is! String || !_id.hasMatch(host)) ||
          !const {'approved', 'refused'}.contains(value['decision']) ||
          value['result'] is! String ||
          !_code.hasMatch(value['result'] as String) ||
          dropped is! int ||
          dropped < 0) {
        return null;
      }
      return AuditRecord(
        time: time.toUtc(),
        origin: value['origin'] as String,
        capability: value['capability'] as String,
        version: version,
        operation: value['op'] as String,
        hosts: List.unmodifiable(hosts.cast<String>()),
        approved: value['decision'] == 'approved',
        result: value['result'] as String,
        dropped: dropped,
      );
    } on Object {
      return null;
    }
  }
}

/// Host IDs named by the arguments, as the audit may keep them; anything else is left out.
List<String> auditHosts(Map<String, Object?> args) => [
  for (final key in const ['hostId', 'host', 'fromHostId', 'toHostId'])
    if (args[key] case final String id when _id.hasMatch(id)) id,
];

/// Daily JSONL files kept for [retention] and within [maxBytes] in total; a write failure only disables it.
class AuditLog {
  AuditLog(
    String directory, {
    this.maxBytes = 20 << 20,
    this.retention = const Duration(days: 30),
    DateTime Function()? now,
  }) : _directory = directory,
       _now = now ?? DateTime.now;

  AuditLog.disabled()
    : _directory = null,
      maxBytes = 20 << 20,
      retention = const Duration(days: 30),
      _now = DateTime.now;

  final String? _directory;
  final int maxBytes;
  final Duration retention;
  final DateTime Function() _now;
  Future<void> _tail = Future.value();
  var _failed = false, _closing = false, _dropped = 0;
  String? _pruned;

  bool get enabled => _directory != null && !_failed && !_closing;
  Future<void> get idle => _tail;

  void record({
    required String origin,
    required String capability,
    required int version,
    required String operation,
    required List<String> hosts,
    required bool approved,
    required String result,
  }) {
    if (!enabled || !_capability.hasMatch(capability) || !_id.hasMatch(operation)) return;
    final time = _now().toUtc();
    _tail = _tail.then((_) async {
      if (_failed) return;
      try {
        final line = AuditRecord(
          time: time,
          origin: origin,
          capability: capability,
          version: version,
          operation: operation,
          hosts: [
            for (final host in hosts.take(4))
              if (_id.hasMatch(host)) host,
          ],
          approved: approved,
          result: result,
          dropped: _dropped,
        ).toJson();
        if (await _append(time, utf8.encode('${jsonEncode(line)}\n'))) {
          _dropped = 0;
        } else {
          _dropped++;
        }
      } on Object {
        _failed = true;
      }
    });
  }

  static String _day(DateTime time) =>
      '${time.year.toString().padLeft(4, '0')}${time.month.toString().padLeft(2, '0')}${time.day.toString().padLeft(2, '0')}';

  Future<List<(File, String)>> _files() async {
    final directory = Directory(_directory!);
    if (!await directory.exists()) return [];
    final files = <(File, String)>[];
    await for (final entity in directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments.last;
      final match = _fileName.firstMatch(name);
      if (match != null && entity is File) files.add((entity, match.group(1)!));
    }
    files.sort((a, b) => a.$2.compareTo(b.$2));
    return files;
  }

  /// False when today's file alone is already at the limit, so the record is dropped.
  Future<bool> _append(DateTime time, List<int> bytes) async {
    final directory = Directory(_directory!);
    if (await FileSystemEntity.type(directory.path, followLinks: false) == FileSystemEntityType.notFound) {
      await directory.create(recursive: true);
    }
    if (await FileSystemEntity.type(directory.path, followLinks: false) != FileSystemEntityType.directory) {
      throw const FileSystemException('audit directory');
    }
    final today = _day(time);
    final files = await _files();
    if (_pruned != today) {
      final oldest = _day(time.subtract(retention));
      for (final (file, _) in files.where((entry) => entry.$2.compareTo(oldest) < 0).toList()) {
        await file.delete();
        files.removeWhere((entry) => entry.$1.path == file.path);
      }
      _pruned = today;
    }
    var total = 0;
    final sizes = <String, int>{};
    for (final (file, _) in files) {
      total += sizes[file.path] = await file.length();
    }
    for (final (file, day) in List.of(files)) {
      if (total + bytes.length <= maxBytes || day == today) break;
      total -= sizes[file.path]!;
      await file.delete();
    }
    if (total + bytes.length > maxBytes) return false;
    final current = File('${directory.path}/audit-$today.jsonl');
    if (await FileSystemEntity.type(current.path, followLinks: false) case final type
        when type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) {
      throw const FileSystemException('audit file');
    }
    await current.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    return true;
  }

  /// The newest records first, skipping lines that are not exactly the audit format.
  Future<List<AuditRecord>> readRecent({int limit = 500}) {
    final result = Completer<List<AuditRecord>>();
    _tail = _tail.then((_) async {
      try {
        if (_directory == null) return result.complete(const []);
        final records = <AuditRecord>[];
        for (final (file, _) in (await _files()).reversed) {
          if (await file.length() > maxBytes) continue;
          final lines = const LineSplitter().convert(utf8.decode(await file.readAsBytes(), allowMalformed: true));
          for (final line in lines.reversed) {
            final record = line.length <= 2048 ? AuditRecord.parse(line) : null;
            if (record != null) records.add(record);
            if (records.length == limit) return result.complete(List.unmodifiable(records));
          }
        }
        result.complete(List.unmodifiable(records));
      } on Object catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<void> close() async {
    _closing = true;
    await _tail;
  }
}
