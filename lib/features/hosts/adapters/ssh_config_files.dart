import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../domain/ssh_config.dart';

class SshConfigFile {
  const SshConfigFile(this.name, this.input, this.home, this.username);

  final String name, home, username;
  final SshConfigInput input;
}

/// Expands Includes in place, within the limits of docs/HOST_IMPORT.md. No commands or key files are read.
Future<SshConfigFile> readSshConfig(String path, {String? homeDirectory}) async {
  final home = homeDirectory ?? Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  final username = Platform.environment['USERNAME'] ?? Platform.environment['USER'] ?? '';
  final lines = <SshConfigLine>[];
  final issues = <SshConfigIssue>[];
  var complete = true, files = 0, bytes = 0;
  final stack = <String>{};
  final selected = File(path).absolute;
  final root = selected.parent.path;

  String slashes(String path) => Platform.isWindows ? path.replaceAll(r'\', '/') : path;
  String canonical(String path) => Platform.isWindows ? slashes(path).toLowerCase() : path;
  String display(String path) {
    for (final (base, prefix) in [(root, ''), if (home.isNotEmpty) (home, '~/')]) {
      if (!canonical(path).startsWith('${canonical(base)}/')) continue;
      return '$prefix${slashes(path).substring(base.length + 1)}';
    }
    return slashes(path);
  }

  void report(SshConfigIssueKind kind, String file, int line) =>
      issues.add(SshConfigIssue(kind, file, line, 'include'));

  /// Something that exists was left out, so no host here can be trusted to have its full route.
  void problem(SshConfigIssueKind kind, String file, int line) {
    complete = false;
    report(kind, file, line);
  }

  Future<List<File>> expand(String pattern, String source, int line) async {
    var rest = slashes(pattern);
    var base = root;
    if (rest.startsWith('~/') && home.isNotEmpty) {
      base = home;
      rest = rest.substring(2);
    } else if (Platform.isWindows && RegExp('^[a-zA-Z]:/').hasMatch(rest)) {
      base = rest.substring(0, 2);
      rest = rest.substring(3);
    } else if (!Platform.isWindows && rest.startsWith('/')) {
      base = '';
      rest = rest.substring(1);
    }
    if (rest.startsWith('/') ||
        rest.startsWith('~') ||
        rest.contains('**') ||
        rest.contains(RegExp(r'[$%\[]')) ||
        (Platform.isWindows && rest.contains(':'))) {
      problem(SshConfigIssueKind.includeUnsupported, source, line);
      return [];
    }
    final before = issues.length;
    var paths = [base];
    for (final part in rest.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (!part.contains(RegExp('[*?]'))) {
        // Joined, not looked up in a listing: a parent such as /home may be passable without being listable.
        paths = [for (final path in paths) '$path/$part'];
        continue;
      }
      final next = <String>[];
      for (final path in paths) {
        final directory = Directory('$path/');
        if (!await directory.exists()) continue;
        try {
          await for (final entry in directory.list(followLinks: false)) {
            final name = entry.uri.pathSegments.lastWhere((p) => p.isNotEmpty);
            if (name.startsWith('.') && !part.startsWith('.')) continue;
            if (sshConfigPatternMatches(part, name)) next.add('$path/$name');
          }
        } on FileSystemException {
          problem(SshConfigIssueKind.unreadable, source, line);
        }
        if (next.length > sshConfigMaxFiles) {
          problem(SshConfigIssueKind.includeLimit, source, line);
          return [];
        }
      }
      paths = next..sort();
    }
    final found = [
      for (final path in paths)
        if (await FileSystemEntity.type(path) == FileSystemEntityType.file) File(path),
    ];
    // OpenSSH skips an Include that matches nothing, so this alone does not make the config incomplete.
    if (found.isEmpty && issues.length == before) report(SshConfigIssueKind.includeMissing, source, line);
    return found;
  }

  Future<void> read(File file, int depth, String source, int line, SshConfigLine outer) async {
    if (depth > sshConfigMaxIncludeDepth || ++files > sshConfigMaxFiles) {
      problem(SshConfigIssueKind.includeLimit, source, line);
      return;
    }
    String? identity;
    try {
      final resolved = canonical(await file.resolveSymbolicLinks());
      if (stack.contains(resolved)) {
        problem(SshConfigIssueKind.includeCycle, source, line);
        return;
      }
      stack.add(identity = resolved);
      final contents = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        bytes += chunk.length;
        if (bytes > sshConfigMaxBytes) {
          problem(SshConfigIssueKind.includeLimit, source, line);
          return;
        }
        contents.add(chunk);
      }
      final text = utf8.decode(contents.takeBytes());
      final name = display(file.path);
      final raw = const LineSplitter().convert(text);
      var scope = outer;
      for (var i = 0; i < raw.length; i++) {
        SshConfigDirective? directive;
        try {
          directive = sshConfigDirective(raw[i]);
        } on FormatException {
          lines.add(SshConfigLine(name, i + 1, raw[i]));
          continue;
        }
        if (directive?.keyword case 'host' || 'match') {
          scope = SshConfigLine(name, i + 1, raw[i], resumed: true);
        }
        if (directive?.keyword != 'include') {
          lines.add(SshConfigLine(name, i + 1, raw[i]));
          continue;
        }
        for (final pattern in directive!.arguments) {
          for (final included in await expand(pattern, name, i + 1)) {
            await read(included, depth + 1, name, i + 1, scope);
            lines.add(scope);
          }
        }
      }
    } on FileSystemException {
      problem(SshConfigIssueKind.unreadable, source, line);
    } on FormatException {
      problem(SshConfigIssueKind.malformed, source, line);
    } finally {
      stack.remove(identity);
    }
  }

  final name = display(selected.path);
  await read(selected, 0, name, 0, SshConfigLine(name, 0, 'Host *', resumed: true));
  return SshConfigFile(name, SshConfigInput(lines, issues: issues, complete: complete), home, username);
}
