import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart' as selector;
import 'package:path_provider/path_provider.dart';

import '../../../platform/device_form_factor.dart';
import '../../../platform/mobile_platform.dart';
import '../domain/zmodem.dart';

/// A file the user offered to a remote `rz`.
class ZModemUpload {
  const ZModemUpload({required this.name, required this.length, required this.openRead});

  final String name;
  final int? length;

  /// The file from [offset]; used when the peer resumes a partial transfer.
  final Stream<Uint8List> Function(int offset) openRead;
}

/// The interactive half of ZMODEM, replaced in tests (docs/MODULES.md §3).
abstract interface class ZModemFiles {
  /// Where a remote `sz` offer should be written; null abandons the session.
  Future<String?> saveLocation(String suggestedName);

  /// Files to send to a remote `rz`; empty abandons the session.
  Future<List<ZModemUpload>> pickUploads();
}

class SystemZModemFiles implements ZModemFiles {
  const SystemZModemFiles();

  @override
  Future<String?> saveLocation(String suggestedName) async {
    final name = zmodemFileName(suggestedName);
    if (isMobilePlatform) return _mobilePath(name);
    try {
      final location = await selector.getSaveLocation(suggestedName: name);
      return location?.path;
    } on Object {
      // A platform without a save dialog still lets the terminal receive into Downloads.
      final directory = await _downloads();
      await directory.create(recursive: true);
      return _unique(File('${directory.path}${Platform.pathSeparator}$name')).path;
    }
  }

  @override
  Future<List<ZModemUpload>> pickUploads() async {
    final picked = await selector.openFiles();
    return [
      for (final file in picked)
        ZModemUpload(
          name: zmodemFileName(file.name),
          length: await _length(file),
          openRead: (offset) => _read(file, offset),
        ),
    ];
  }

  static Future<int?> _length(selector.XFile file) async {
    try {
      return await file.length();
    } on Object {
      return null;
    }
  }

  static Stream<Uint8List> _read(selector.XFile file, int offset) async* {
    var skip = offset;
    await for (final chunk in file.openRead()) {
      if (skip >= chunk.length) {
        skip -= chunk.length;
        continue;
      }
      yield skip == 0 ? chunk : chunk.sublist(skip);
      skip = 0;
    }
  }

  static Future<String?> _mobilePath(String name) async {
    final shared = await MobilePlatform.sharedStoragePath();
    Directory root;
    if (shared != null) {
      root = Directory('$shared${Platform.pathSeparator}Download');
    } else {
      try {
        root = Directory('${(await getApplicationDocumentsDirectory()).path}${Platform.pathSeparator}Download');
      } on Object {
        return null;
      }
    }
    try {
      await root.create(recursive: true);
      return _unique(File('${root.path}${Platform.pathSeparator}$name')).path;
    } on Object {
      return null;
    }
  }

  static Future<Directory> _downloads() async {
    try {
      final directory = await getDownloadsDirectory();
      if (directory != null) return directory;
    } on Object {
      // Platforms without a Downloads folder fall through to the home directory.
    }
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    return Directory(
      home == null || home.isEmpty
          ? Platform.environment['TEMP'] ?? Directory.systemTemp.path
          : '$home${Platform.pathSeparator}Downloads',
    );
  }

  static File _unique(File file) {
    if (!file.existsSync()) return file;
    final dot = file.path.lastIndexOf('.');
    final head = dot > file.path.length - 8 ? file.path.substring(0, dot) : file.path;
    final tail = dot > file.path.length - 8 ? file.path.substring(dot) : '';
    for (var i = 1; i < 1000; i++) {
      final candidate = File('$head ($i)$tail');
      if (!candidate.existsSync()) return candidate;
    }
    return file;
  }
}
