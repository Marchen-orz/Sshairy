import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/json_file.dart';
import '../../settings/api.dart';
import '../domain/ai_terminal.dart';
import '../domain/command_assistance.dart';

final commandHistoryStoreProvider = Provider<CommandHistoryStore>((ref) {
  final store = CommandHistoryStore(
    '${ref.watch(dataDirProvider)}/command_history.json',
    enabled: () => ref.read(settingsProvider).get(SettingKeys.persistentHistory),
  );
  ref.listen(settingsProvider.select((s) => s.get(SettingKeys.persistentHistory)), (_, on) {
    if (!on) unawaited(store.deleteAll());
  });
  if (!store.enabled()) unawaited(store.deleteAll());
  ref.onDispose(store.flush);
  return store;
});

/// Owns command_history.json (docs/TERMINAL_ASSISTANCE.md): per-key command lists, newest first, written shortly after
/// each change. Nothing is read or written while the setting is off.
class CommandHistoryStore {
  CommandHistoryStore(String path, {required this.enabled, this.delay = const Duration(seconds: 1)})
    : _file = JsonFile(path, validate: _validate);

  static const limit = 500;
  final bool Function() enabled;
  final Duration delay;
  final JsonFile _file;
  Map<String, List<String>>? _entries;
  Timer? _timer;
  Future<void> _pending = Future.value();

  static void _validate(Map<String, dynamic> json) {
    final hosts = json['hosts'];
    if (hosts is! Map) throw const FormatException('invalid command history');
    for (final list in hosts.values) {
      if (list is! List || list.any((command) => command is! String)) {
        throw const FormatException('invalid command history');
      }
    }
  }

  Map<String, List<String>> get _loaded => _entries ??= _read();

  Map<String, List<String>> _read() {
    try {
      final hosts = _file.read()?['hosts'] as Map<String, dynamic>? ?? const {};
      return {
        for (final MapEntry(:key, :value) in hosts.entries)
          key: [
            for (final command in (value as List).cast<String>())
              if (_keep(command)) command,
          ].take(limit).toList(),
      };
    } on JsonFileError {
      // A damaged file only loses saved suggestions; it is left in place and never overwritten silently.
      return {};
    }
  }

  static bool _keep(String command) =>
      commandIsSingleLine(command) &&
      command.trim().isNotEmpty &&
      !command.startsWith(' ') &&
      !terminalAiSensitiveText(command);

  PersistedCommandHistory forKey(String key) => _KeyedHistory(this, key);

  List<String> load(String key) => enabled() ? List.unmodifiable(_loaded[key] ?? const []) : const [];

  void remember(String key, String command) {
    if (!enabled() || !_keep(command)) return;
    final list = _loaded.putIfAbsent(key, () => []);
    list
      ..remove(command)
      ..insert(0, command);
    if (list.length > limit) list.removeRange(limit, list.length);
    _schedule();
  }

  void clear(String key) {
    if (!enabled() || _loaded.remove(key) == null) return;
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(flush()));
  }

  /// Writes what changed; turning the setting off in the meantime drops it instead.
  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    final entries = _entries;
    if (entries == null || !enabled()) return _pending;
    final data = {
      'hosts': {for (final MapEntry(:key, :value) in entries.entries) key: List.of(value)},
    };
    return _pending = _pending.then((_) => _file.write(data)).catchError((Object _) {});
  }

  Future<void> deleteAll() {
    _timer?.cancel();
    _timer = null;
    _entries = null;
    return _pending = _pending.then((_) async {
      try {
        await File(_file.path).delete();
      } on FileSystemException {
        // Already absent.
      }
      try {
        await File('${_file.path}.lock').delete();
      } on FileSystemException {
        // Never created or still held.
      }
    });
  }
}

class _KeyedHistory implements PersistedCommandHistory {
  const _KeyedHistory(this._store, this._key);
  final CommandHistoryStore _store;
  final String _key;

  @override
  List<String> load() => _store.load(_key);
  @override
  void remember(String command) => _store.remember(_key, command);
  @override
  void clear() => _store.clear(_key);
}
