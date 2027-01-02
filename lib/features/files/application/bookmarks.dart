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
  static const maxAliasLength = 80;

  static String _normalizeAlias(String? raw) {
    final clean = (raw ?? '').replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    return clean.length <= maxAliasLength ? clean : clean.substring(0, maxAliasLength).trimRight();
  }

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
      if (json.containsKey('aliases') && json['aliases'] != null) {
        final aliases = json['aliases'];
        if (aliases is! Map) throw const FormatException('invalid bookmark aliases');
        for (final MapEntry(:key, :value) in aliases.entries) {
          if (key is! String || key.isEmpty || value is! Map) {
            throw const FormatException('invalid bookmark aliases');
          }
          for (final MapEntry(key: path, value: alias) in value.entries) {
            if (path is! String || path.isEmpty || alias is! String || _normalizeAlias(alias).isEmpty) {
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
  Map<String, Map<String, String>> get hostAliases => Map<String, Map<String, String>>.unmodifiable({
    for (final MapEntry(:key, :value) in _aliases.entries)
      if (key != local && value.isNotEmpty) key: Map<String, String>.unmodifiable(value),
  });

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
              if (path is String && path.isNotEmpty && alias is String)
                if (_normalizeAlias(alias) case final clean when clean.isNotEmpty) path: clean,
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

  Future<void> toggle(String key, String path) => _change(key, path);

  /// Bookmarks [path], keeping it when something else added it meanwhile; a blank [alias] changes no alias.
  /// Returns false when [key] already holds [maxPerHost] folders.
  Future<bool> add(String key, String path, {String? alias}) => _change(key, path, addOnly: true, alias: alias);

  Future<bool> _change(String key, String path, {bool addOnly = false, String? alias}) async {
    final normalized = _normalizeAlias(alias);
    var fits = true;
    void name(Map<String, Map<String, String>> aliases) {
      if (fits && normalized.isNotEmpty) aliases.putIfAbsent(key, () => {})[path] = normalized;
    }

    if (key == local) {
      await _localChange((entries, mapped) {
        final already = entries.values.where((hint) => _resolve(hint) == path).firstOrNull;
        if (already != null) {
          if (addOnly) return;
          entries.remove(already.id);
          mapped.remove(already.id);
        } else if (entries.length < maxPerHost) {
          final hint = portableDirectory(path);
          entries[hint.id] = hint;
          mapped[hint.id] = path;
        } else {
          fits = false;
        }
      }, aliasChange: name);
      return fits;
    }
    final next = _pending.then((_) async {
      final paths = [...?state[key]];
      final aliases = _cloneAliases();
      if (!paths.contains(path)) {
        if (paths.length >= maxPerHost) {
          fits = false;
          return;
        }
        paths.add(path);
      } else if (!addOnly) {
        paths.remove(path);
        aliases[key]?.remove(path);
        if (aliases[key]?.isEmpty ?? false) aliases.remove(key);
      }
      name(aliases);
      final items = {...state, key: List<String>.unmodifiable(paths)}..removeWhere((_, v) => v.isEmpty);
      await _write(items, Map.of(_portable), Map.of(_mapped), aliases);
    });
    _pending = next.catchError((Object _) {});
    await next;
    return fits;
  }

  /// Sets or clears a display alias for an existing bookmarked [path].
  Future<void> setAlias(String key, String path, String? alias) {
    final next = _pending.then((_) async {
      final paths = state[key];
      if (paths == null || !paths.contains(path)) return;
      final normalized = _normalizeAlias(alias);
      if (normalized == (_aliases[key]?[path] ?? '')) return;
      final aliases = _cloneAliases();
      if (normalized.isEmpty) {
        aliases[key]?.remove(path);
        if (aliases[key]?.isEmpty ?? false) aliases.remove(key);
      } else {
        aliases.putIfAbsent(key, () => {})[path] = normalized;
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

  /// Merges remote host bookmarks and aliases from Device Link; [local] and unrelated hosts stay intact.
  /// Returns the number of added paths or updated aliases.
  Future<int> mergeSynced(
    Map<String, List<String>> incoming, {
    Map<String, Map<String, String>> aliases = const {},
    bool clearMissingAliases = false,
  }) {
    var changed = 0;
    final next = _pending.then((_) async {
      final items = <String, List<String>>{
        for (final MapEntry(:key, :value) in state.entries) key: List<String>.of(value),
      };
      final nextAliases = _cloneAliases();
      final changedEntries = <(String, String)>{};

      for (final MapEntry(:key, :value) in incoming.entries) {
        if (key.isEmpty || key == local) continue;
        final paths = items.putIfAbsent(key, () => []);
        for (final rawPath in value) {
          if (rawPath.isEmpty || paths.contains(rawPath)) continue;
          if (paths.length >= maxPerHost) break;
          paths.add(rawPath);
          changedEntries.add((key, rawPath));
        }
        if (paths.isEmpty) items.remove(key);
      }

      for (final MapEntry(:key, :value) in aliases.entries) {
        if (key.isEmpty || key == local) continue;
        final paths = items[key];
        if (paths == null || paths.isEmpty) continue;
        for (final MapEntry(key: path, value: rawAlias) in value.entries) {
          if (path.isEmpty || !paths.contains(path)) continue;
          final normalized = _normalizeAlias(rawAlias);
          if (normalized.isEmpty) continue;
          final currentAlias = nextAliases[key]?[path] ?? '';
          if (normalized == currentAlias) continue;
          nextAliases.putIfAbsent(key, () => {})[path] = normalized;
          changedEntries.add((key, path));
        }
      }

      if (clearMissingAliases) {
        for (final MapEntry(:key, :value) in incoming.entries) {
          if (key.isEmpty || key == local) continue;
          final hostMap = nextAliases[key];
          if (hostMap == null || hostMap.isEmpty) continue;
          for (final path in value) {
            if (path.isEmpty) continue;
            if (_normalizeAlias(aliases[key]?[path]).isEmpty && hostMap.remove(path) != null) {
              changedEntries.add((key, path));
            }
          }
          if (hostMap.isEmpty) nextAliases.remove(key);
        }
      }

      changed = changedEntries.length;
      if (changed == 0) return;
      final normalizedItems = <String, List<String>>{
        for (final MapEntry(:key, :value) in items.entries)
          if (value.isNotEmpty) key: List<String>.unmodifiable(value),
      };
      await _write(normalizedItems, Map.of(_portable), Map.of(_mapped), nextAliases);
    });
    _pending = next.catchError((Object _) {});
    return next.then((_) => changed);
  }

  /// Moves a bookmark from [from] to [to] within [key], preserving aliases and unmapped local entries.
  Future<void> reorder(String key, int from, int to) {
    if (from == to || from < 0 || to < 0) return Future.value();
    if (key == local) {
      final next = _pending.then((_) async {
        final entries = Map.of(_portable), mapped = Map.of(_mapped);
        final visibleEntries = <MapEntry<String, PortableDirectory>>[];
        final hiddenEntries = <MapEntry<String, PortableDirectory>>[];
        final seen = <String>{};
        for (final entry in entries.entries) {
          final resolved = mapped[entry.key] ?? resolvePortableDirectory(entry.value);
          if (resolved != null && seen.add(resolved)) {
            visibleEntries.add(entry);
          } else {
            hiddenEntries.add(entry);
          }
        }
        if (from >= visibleEntries.length || to >= visibleEntries.length) return;
        visibleEntries.insert(to, visibleEntries.removeAt(from));
        entries
          ..clear()
          ..addEntries(visibleEntries)
          ..addEntries(hiddenEntries);
        final aliases = _cloneAliases();
        final visible = _visible(entries, mapped);
        if (aliases[local] case final localAliases?) {
          final kept = visible.toSet();
          localAliases.removeWhere((p, _) => !kept.contains(p));
          if (localAliases.isEmpty) aliases.remove(local);
        }
        final items = {...state, local: visible}..removeWhere((_, paths) => paths.isEmpty);
        await _write(items, entries, mapped, aliases);
      });
      _pending = next.catchError((Object _) {});
      return next;
    }
    final next = _pending.then((_) async {
      final existing = state[key];
      if (existing == null || from >= existing.length || to >= existing.length) return;
      final paths = List<String>.of(existing);
      paths.insert(to, paths.removeAt(from));
      final items = {...state, key: List<String>.unmodifiable(paths)};
      await _write(items, Map.of(_portable), Map.of(_mapped), _cloneAliases());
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
        local: ?aliases[local],
        for (final MapEntry(:key, :value) in items.entries)
          if (key != local && aliases[key] != null)
            key: {for (final p in value) p: ?aliases[key]![p]},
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
      final visible = _visible(entries, mapped);
      if (aliases[local] case final localAliases?) {
        final kept = visible.toSet();
        localAliases.removeWhere((p, _) => !kept.contains(p));
        if (localAliases.isEmpty) aliases.remove(local);
      }
      final items = {...state, local: visible}..removeWhere((_, paths) => paths.isEmpty);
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

  Future<void> mapLocal(String id, String path) {
    String? previousPath;
    return _localChange(
      (entries, mapped) {
        final hint = entries[id];
        if (hint != null && resolvePortableDirectory(portableDirectory(path)) != null) {
          previousPath = _resolve(hint);
          mapped[id] = path;
        }
      },
      aliasChange: (aliases) {
        if (previousPath != null && previousPath != path) {
          final existing = aliases[local]?.remove(previousPath);
          if (existing != null) aliases.putIfAbsent(local, () => {})[path] = existing;
        }
      },
    );
  }
}
