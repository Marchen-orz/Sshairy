import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';

import 'vault_crypto.dart';

const maxBackupBytes = 32 * 1024 * 1024;
const _extension = 'sshairy-backup';
const _type = XTypeGroup(extensions: [_extension], uniformTypeIdentifiers: ['public.data']);

Future<String?> pickBackup() async => (await openFile(acceptedTypeGroups: [_type]))?.path;

Future<String?> pickBackupDestination() async {
  final date = DateTime.now().toIso8601String().substring(0, 10);
  final location = await getSaveLocation(suggestedName: 'sshairy-$date.$_extension', acceptedTypeGroups: [_type]);
  final path = location?.path;
  if (path == null || path.toLowerCase().endsWith('.$_extension')) return path;
  return '$path.$_extension';
}

Future<String> readBackup(String path) async {
  final file = File(path);
  var total = 0;
  final reader = file.openRead().map((chunk) {
    total += chunk.length;
    if (total > maxBackupBytes) throw const BackupTooLarge();
    return chunk;
  });
  return utf8.decoder.bind(reader).join();
}

class BackupTooLarge implements Exception {
  const BackupTooLarge();
}

class BackupAlreadyExists implements Exception {
  const BackupAlreadyExists();
}

/// Prepare and flush ciphertext before publishing. Do not replace an existing user backup.
Future<void> writeBackup(String path, String encrypted) async {
  if (encrypted.length > maxBackupBytes) throw const BackupTooLarge();
  final target = File(path);
  final temporary = File('$path.${newVaultId()}.part');
  await temporary.create(exclusive: true);
  var reserved = false;
  var published = false;
  try {
    await temporary.writeAsString(encrypted, flush: true);
    try {
      await target.create(exclusive: true);
      reserved = true;
    } on PathExistsException {
      throw const BackupAlreadyExists();
    }
    await temporary.rename(path);
    published = true;
  } finally {
    if (!published && await temporary.exists()) await temporary.delete();
    if (reserved && !published && await target.exists()) await target.delete();
  }
}
