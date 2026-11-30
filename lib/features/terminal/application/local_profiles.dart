import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/data_dir.dart';
import '../../../foundation/json_file.dart';
import '../../../platform/local_paths.dart';
import '../adapters/local_shells.dart';
import '../domain/local_profile.dart';
import '../domain/terminal_target.dart';

final localProfilesProvider = NotifierProvider<LocalProfiles, List<LocalProfile>>(LocalProfiles.new);

/// Owns local_terminals.json; writes land before the list changes.
class LocalProfiles extends Notifier<List<LocalProfile>> {
  late final _file = JsonFile(
    '${ref.read(dataDirProvider)}/local_terminals.json',
    backups: true,
    validate: (json) {
      if (json['terminals'] is! List) throw const FormatException('invalid local terminals');
      final ids = <String>{};
      for (final entry in json['terminals'] as List) {
        final profile = LocalProfile.fromJson((entry as Map).cast());
        profile.validate();
        if (!ids.add(profile.id)) throw const FormatException('duplicate local terminal');
      }
    },
  );
  Future<void> _pending = Future.value();

  /// The file behind this state, for restoring a snapshot from settings.
  JsonFile get storage => _file;

  @override
  List<LocalProfile> build() => List.unmodifiable([
    for (final entry in _file.read()?['terminals'] as List<dynamic>? ?? const [])
      LocalProfile.fromJson((entry as Map).cast()),
  ]);

  Future<void> get saved => _pending.then((_) => _file.idle);

  Future<void> _change(List<LocalProfile> Function() change) {
    final next = _pending.then((_) async {
      final items = change();
      await _file.write({
        'schemaVersion': 1,
        'terminals': [for (final p in items) p.toJson()],
      });
      state = List.unmodifiable(items);
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> save(LocalProfile profile) => _change(() {
    profile.validate();
    final index = state.indexWhere((p) => p.id == profile.id);
    return index < 0 ? [...state, profile] : ([...state]..[index] = profile);
  });

  static Map<String, Object?> portableJson(LocalProfile profile) => {
    'id': profile.id,
    'label': profile.label,
    ..._hint(profile).toJson(),
  };

  static PortableLocalShell _hint(LocalProfile profile) =>
      profile.portable ??
      PortableLocalShell(
        profile.shell!.kind,
        portableDirectory(profile.directory),
        variant: profile.shell!.kind == LocalShellKind.unix ? profile.shell!.name : null,
      );

  static LocalProfile parsePortable(Map<String, Object?> json) => LocalProfile(
    id: json['id'] as String,
    label: json['label'] as String,
    shell: null,
    portable: PortableLocalShell.fromJson(json),
  )..validate();

  static LocalTerminalTarget? resolve(LocalProfile profile, List<LocalShell> discovered) {
    final hint = profile.portable;
    if (hint == null) return profile.target;
    final mapped = profile.target;
    if (mapped != null) {
      if (!discovered.contains(mapped.shell)) return null;
      if (profile.directory.isNotEmpty && resolvePortableDirectory(portableDirectory(profile.directory)) == null) {
        return null;
      }
      return mapped;
    }
    final shells = discovered.where((s) => s.kind == hint.kind && (hint.variant == null || s.name == hint.variant));
    final path = resolvePortableDirectory(hint.directory);
    return shells.length == 1 && path != null
        ? LocalTerminalTarget(shells.single, directory: path, label: profile.label)
        : null;
  }

  LocalTerminalTarget? resolveForLaunch(LocalProfile profile) =>
      profile.portable == null ? profile.target : resolve(profile, discoverLocalShells());

  Future<void> replaceSynced(List<LocalProfile> incoming) => _change(() {
    final current = {for (final p in state) p.id: p};
    return [
      for (final profile in incoming)
        if (current[profile.id] case final before?
            when _hint(before).toJson().toString() == profile.portable!.toJson().toString())
          LocalProfile(
            id: profile.id,
            label: profile.label,
            shell: before.shell,
            directory: before.directory,
            portable: before.portable,
          )
        else
          profile,
    ];
  });

  Future<void> delete(String id) => _change(() => state.where((p) => p.id != id).toList());
}
