import 'dart:io';

import '../../../foundation/secret.dart';
import '../domain/host_import.dart';
import '../domain/ssh_config.dart';
import 'finalshell_login.dart' show ImportSourceChanged;
import 'host_import_files.dart' show decodeImportText;

/// Reads the Password cells of a user-chosen Netcatty export. Results are short-lived, never provider state.
class NetcattyLogin {
  const NetcattyLogin();

  Future<Map<String, Secret>> load(
    String path,
    List<SshConfigHost> sources, {
    required String defaultUser,
    bool strict = false,
  }) async {
    final result = <String, Secret>{};
    if (sources.isEmpty) return result;
    final values = <String, String>{};
    try {
      final file = File(path);
      if (await file.length() > importMaxFileBytes) throw const ImportSourceChanged();
      final text = decodeImportText(await file.readAsBytes());
      final config = parseNetcattyCsv(
        ImportText(sources.first.file, text),
        defaultUser: defaultUser,
        password: (key, value) => values[key] = value,
      );
      final current = {for (final host in config.hosts) host.key: host};
      for (final source in sources) {
        final now = current[source.key];
        if (now == null ||
            now.blocked ||
            now.alias != source.alias ||
            now.address != source.address ||
            now.port != source.port ||
            now.username != source.username ||
            now.keyPath != source.keyPath ||
            now.jumps.join(',') != source.jumps.join(',')) {
          if (strict) throw const ImportSourceChanged();
          continue;
        }
        if (values[source.key] case final value?) result[source.key] = Secret(value);
      }
    } on Object {
      if (strict) throw const ImportSourceChanged();
      result.clear();
    } finally {
      values.clear();
    }
    return result;
  }
}
