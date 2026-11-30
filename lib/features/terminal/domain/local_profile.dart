import '../../../foundation/portable_directory.dart';
import 'terminal_target.dart';

/// A local shell saved in the host library with the folder it starts in (docs/MODULES.md §3). An empty
/// [directory] starts in the home directory.
class LocalProfile {
  const LocalProfile({required this.id, required this.label, required this.shell, this.directory = '', this.portable});

  final String id, label, directory;
  final LocalShell? shell;
  final PortableLocalShell? portable;

  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  LocalTerminalTarget? get target =>
      shell == null ? null : LocalTerminalTarget(shell!, directory: directory.isEmpty ? null : directory, label: label);

  void validate() {
    if (id.isEmpty ||
        label.trim().isEmpty ||
        label.length > 128 ||
        _control.hasMatch(label) ||
        directory.length > 4096 ||
        _control.hasMatch(directory) ||
        (shell == null ? portable == null : !LocalShell.validExecutable(shell!.executable))) {
      throw ArgumentError('invalid local terminal');
    }
  }

  bool matches(String query) {
    final hay = '$label ${shell?.name ?? portable?.kind.name ?? ''} $directory ${portable?.directory.path ?? ''}'
        .toLowerCase();
    return query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).every(hay.contains);
  }

  factory LocalProfile.fromJson(Map<String, Object?> json) => LocalProfile(
    id: json['id'] as String,
    label: json['label'] as String,
    shell: json['shell'] == null ? null : LocalShell.fromJson((json['shell'] as Map).cast()),
    directory: json['directory'] as String? ?? '',
    portable: json['portable'] == null ? null : PortableLocalShell.fromJson(json['portable']),
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    if (shell case final local?) 'shell': local.toJson(),
    if (directory.isNotEmpty) 'directory': directory,
    if (portable case final hint?) 'portable': hint.toJson(),
  };
}

class PortableLocalShell {
  const PortableLocalShell(this.kind, this.directory, {this.variant});
  final LocalShellKind kind;
  final PortableDirectory directory;
  final String? variant;

  factory PortableLocalShell.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('portable shell');
    final kind = LocalShellKind.values.byName(raw['kind'] as String);
    final variant = raw['variant'] as String?;
    if (kind == LocalShellKind.unix && (variant == null || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(variant))) {
      throw const FormatException('portable shell');
    }
    return PortableLocalShell(kind, PortableDirectory.fromJson(raw['directory']), variant: variant);
  }

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'directory': directory.toJson(),
    if (variant != null) 'variant': variant,
  };
}
