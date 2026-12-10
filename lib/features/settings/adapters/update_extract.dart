import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';

class UpdateExtractFailure implements Exception {
  const UpdateExtractFailure(this.reason);
  final String reason;

  @override
  String toString() => 'UpdateExtractFailure($reason)';
}

const maxUpdateEntries = 20000;
const maxUpdateBytes = 2 * 1024 * 1024 * 1024;

/// Unpacks a verified update zip into [target] on its own isolate. Entries must stay inside [target]: absolute
/// paths, drive letters, `..`, links and oversized or too many entries fail the whole unpack and leave nothing behind.
Future<void> extractUpdateZip(
  String zipPath,
  String target, {
  int maxEntries = maxUpdateEntries,
  int maxBytes = maxUpdateBytes,
}) async {
  try {
    await Isolate.run(() => _extract(zipPath, target, maxEntries, maxBytes));
  } on Object {
    try {
      await Directory(target).delete(recursive: true);
    } on FileSystemException {
      // The caller removes the staging directory as well.
    }
    rethrow;
  }
}

/// The relative path of a zip entry, or null when it could leave the target directory.
String? safeEntryPath(String name) {
  final path = name.replaceAll('\\', '/');
  if (path.isEmpty || path.startsWith('/') || path.contains('\u0000')) return null;
  final parts = path.split('/').where((part) => part.isNotEmpty).toList();
  if (parts.isEmpty) return null;
  for (final part in parts) {
    if (part == '..' || part == '.' || part.contains(':')) return null;
  }
  return parts.join('/');
}

void _extract(String zipPath, String target, int maxEntries, int maxBytes) {
  final root = Directory(target)..createSync(recursive: true);
  final input = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    if (archive.length > maxEntries) throw const UpdateExtractFailure('entries');
    var total = 0;
    for (final entry in archive) {
      final relative = safeEntryPath(entry.name);
      if (relative == null || entry.isSymbolicLink) throw const UpdateExtractFailure('path');
      final destination = '${root.path}${Platform.pathSeparator}${relative.replaceAll('/', Platform.pathSeparator)}';
      if (!entry.isFile) {
        Directory(destination).createSync(recursive: true);
        continue;
      }
      total += entry.size;
      if (total > maxBytes) throw const UpdateExtractFailure('size');
      File(destination).parent.createSync(recursive: true);
      final output = OutputFileStream(destination);
      try {
        entry.writeContent(output);
      } finally {
        output.closeSync();
      }
    }
  } finally {
    input.closeSync();
  }
}
