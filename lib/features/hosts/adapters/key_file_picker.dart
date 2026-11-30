import 'dart:io';

import 'package:file_selector/file_selector.dart' as selector;

/// A private key file from the system dialog, opened in `~/.ssh` when it exists; null when cancelled.
Future<String?> pickKeyFile() async {
  final ssh = Directory('${Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? ''}/.ssh');
  final file = await selector.openFile(initialDirectory: ssh.existsSync() ? ssh.path : null);
  return file?.path;
}
