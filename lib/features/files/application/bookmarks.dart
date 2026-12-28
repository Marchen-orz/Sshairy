import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/json_file.dart';
import '../../../foundation/portable_directory.dart';
import '../../../platform/local_paths.dart';

final bookmarksProvider = NotifierProvider<Bookmarks, Map<String, List<String>>>(Bookmarks.new);

/// Owns bookmarks.json: folders saved per host id, or under [local] for this computer.
class Bookmarks extends Notifier<Map<String, List<String>>> {
  static const local = 'local';
  static const maxPerHost = 50;

  late final _file = JsonFile(
    '${ref.read(dataDirProvider)}/bookmarks.json',
    backups: true,
    validate: (json) {
      final hosts = json['bookmarks'];
      if (hosts is! Map) throw const FormatException('invalid bookmarks');
      if (json['localPortable'] case final Map entries) {
        for (final MapEntry(:key, :value) in entries.entries) {
          if (key != PortableDirectory.fromJson(value).id) throw const FormatException('invalid local bookmark');
        }
      }
      for (final paths in hosts.values) {
        if (paths is! List || paths.any((p) => p is! String || p.isEmpty)) {
          throw const FormatException('invalid bookmarks');
        }
      }
      if (json['aliases'] case final Map aliases) {
        for (final MapEntry(:key, :value) in aliases.entries) {
          if (key is! String || key.isEmpty || value is! Map) {
            throw const FormatException('invalid bookmark aliases');
          }
          for (final MapEntry(key: path, value: alias) in value.entries) {
            if (path is! String || path.isEmpty || alias is! String || alias.isEmpty) {
              throw const FormatException('invalid bookmark alias');
            }
          }
        }
      }
    },
  );
  Future<void> _pending = Future.value();

  final _portable = <String, PortableDirectory>{};
  final _mapped = <String, String>{};
  final _aliases = <String, Map<String, String>>{};
  Map<String, PortableDirectory> get portableLocal => Map.unmodifiable(_portable);
  Map<String, PortableDirectory> get unmappedLocal => {
    for (final e in _portable.entries)
      if (_resolve(e.value) == null) e.key: e.value,
  };
  String? aliasOf(String key, String path) => _aliases[key]?[path];

  @override
  Map<String, List<String>> build() {
    final json = _file.read();
    final hosts = <String, List<String>>{
      for (final MapEntry(:key, :value) in ((json?['bookmarks'] as Map?) ?? const {}).entries)
        key as String: List<String>.unmodifiable((value as List).cast<String>()),
    };
    _portable.clear();
    _mapped.clear();
    _aliases.clear();
    if (json?['aliases'] case final Map aliases) {
      for (final MapEntry(:key, :value) in aliases.entries) {
        if (key is String && key.isNotEmpty && value is Map) {
          final map = <String, String>{
            for (final MapEntry(key: path, value: alias) in value.entries)
              if (path is String && path.isNotEmpty && alias is String && alias.trim().isNotEmpty) path: alias.trim(),
          };
          if (map.isNotEmpty) _aliases[key] = map;
        }
      }
    }
    if (json?['localPortable'] case final Map entries) {
      for (final MapEntry(:key, :value) in entries.entries) {
        _portable[key as String] = PortableDirectory.fromJson(value);
      }
      if (json?['localMapped'] case final Map paths) {
        for (final MapEntry(:key, :value) in paths.entries) {
          if (key is String && value is String && _portable.containsKey(key)) _mapped[key] = value;
        }
      }
      hosts[local] = _visible(_portable, _mapped);
    } else {
      for (final path in hosts[local] ?? const <String>[]) {
        final hint = portableDirectory(path);
        _portable[hint.id] = hint;
        _mapped[hint.id] = path;
      }
    }
    return Map.unmodifiable(hosts);
  }

  String? _resolve(PortableDirectory hint) => _mapped[hint.id] ?? resolvePortableDirectory(hint);
  static List<String> _visible(Map<String, PortableDirectory> entries, Map<String, String> mapped) =>
      List.unmodifiable({for (final hint in entries.values) ?(mapped[hint.id] ?? resolvePortableDirectory(hint))});

  Map<String, Map<String, String>> _cloneAliases() => {
    for (final e in _aliases.entries)
      if (e.value.isNotEmpty) e.key: Map<String, String>.of(e.value),
  };

  Future<void> _write(
    Map<String, List<String>> items,
    Map<String, PortableDirectory> entries,
    Map<String, String> mapped, [
    Map<String, Map<String, String>>? nextAliases,
  ]) async {
    final aliases = <String, Map<String, String>>{
      for (final e in (nextAliases ?? _cloneAliases()).entries)
        if (e.value.isNotEmpty) e.key: Map<String, String>.of(e.value),
    };
    await _file.write({
      'schemaVersion': 1,
      'bookmarks': items,
      if (aliases.isNotEmpty) 'aliases': aliases,
      'localPortable': entries.map((id, hint) => MapEntry(id, hint.toJson())),
      'localMapped': mapped,
    });
    _portable
      ..clear()
      ..addAll(entries);
    _mapped
      ..clear()
      ..addAll(mapped);
    _aliases
      ..clear()
      ..addAll(aliases);
    state = Map.unmodifiable(items);
  }

  Future<void> toggle(String key, String path) {
    if (key == local) {
      String? removedPath;
      return _localChange(
        (entries, mapped) {
          final already = entries.values.where((hint) => _resolve(hint) == path).firstOrNull;
          if (already != null) {
            removedPath = _resolve(already);
            entries.remove(already.id);
            mapped.remove(already.id);
          } else if (entries.length < maxPerHost) {
            final hint = portableDirectory(path);
            entries[hint.id] = hint;
            mapped[hint.id] = path;
          }
        },
        aliasChange: (aliases) {
          if (removedPath != null) {
            aliases[local]?.remove(removedPath);
            if (aliases[local]?.isEmpty ?? false) aliases.remove(local);
          }
        },
      );
    }
    final next = _pending.then((_) async {
      final paths = [...?state[key]];
      final aliases = _cloneAliases();
      if (paths.remove(path)) {
        aliases[key]?.remove(path);
        if (aliases[key]?.isEmpty ?? false) aliases.remove(key);
      } else {
        if (paths.length >= maxPerHost) return;
        paths.add(path);
      }
      final items = {...state, key: List<String>.unmodifiable(paths)}..removeWhere((_, v) => v.isEmpty);
      await _write(items, Map.of(_portable), Map.of(_mapped), aliases);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  /// Sets or clears a display alias for an existing bookmarked [path].
  Future<void> setAlias(String key, String path, String? alias) {
    final next = _pending.then((_) async {
      final paths = state[key];
      if (paths == null || !paths.contains(path)) return;
      final aliases = _cloneAliases();
      final trimmed = alias?.trim() ?? '';
      if (trimmed.isEmpty) {
        aliases[key]?.remove(path);
        if (aliases[key]?.isEmpty ?? false) aliases.remove(key);
      } else {
        aliases.putIfAbsent(key, () => {})[path] = trimmed;
      }
      // Emit a fresh map instance so widgets watching bookmarksProvider rebuild with the new alias.
      final refreshed = <String, List<String>>{
        for (final MapEntry(:key, :value) in state.entries) key: List<String>.unmodifiable(value),
      };
      await _write(refreshed, Map.of(_portable), Map.of(_mapped), aliases);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  /// Replaces host bookmarks with a WebDAV merge result (docs/WEBDAV_SYNC.md §1); [local] stays on this computer.
  Future<void> replaceSynced(Map<String, List<String>> hosts) {
    final next = _pending.then((_) async {
      final items = <String, List<String>>{
        for (final MapEntry(:key, :value) in hosts.entries)
          if (key != local && value.isNotEmpty)
            key: List<String>.unmodifiable(value.where((p) => p.isNotEmpty).take(maxPerHost)),
        local: ?state[local],
      }..removeWhere((_, v) => v.isEmpty);
      final aliases = _cloneAliases();
      final keptAliases = <String, Map<String, String>>{
        if (aliases[local] case final localAliases?) local: localAliases,
        for (final MapEntry(:key, :value) in items.entries)
          if (key != local && aliases[key] != null)
            key: {
              for (final p in value)
                if (aliases[key]![p] case final name?) p: name,
            },
      }..removeWhere((_, v) => v.isEmpty);
      await _write(items, Map.of(_portable), Map.of(_mapped), keptAliases);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> _localChange(
    void Function(Map<String, PortableDirectory>, Map<String, String>) change, {
    void Function(Map<String, Map<String, String>>)? aliasChange,
  }) {
    final next = _pending.then((_) async {
      final entries = Map.of(_portable), mapped = Map.of(_mapped), aliases = _cloneAliases();
      change(entries, mapped);
      aliasChange?.call(aliases);
      final items = {...state, local: _visible(entries, mapped)}..removeWhere((_, paths) => paths.isEmpty);
      await _write(items, entries, mapped, aliases);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> replacePortable(Map<String, PortableDirectory> incoming) => _localChange((entries, mapped) {
    entries
      ..clear()
      ..addAll(incoming);
    mapped.removeWhere((id, _) => !incoming.containsKey(id));
  });

  Future<void> mapLocal(String id, String path) => _localChange((entries, mapped) {
    if (entries.containsKey(id) && resolvePortableDirectory(portableDirectory(path)) != null) mapped[id] = path;
  });
}
