import 'dart:io';

import '../foundation/portable_directory.dart';

String get _home => (Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '');
String _slashes(String path) => Platform.isWindows ? path.replaceAll('\\', '/') : path;

PortableDirectory portableDirectory(String path) {
  if (path.isEmpty) return const PortableDirectory('');
  final normalized = _slashes(path);
  final home = _slashes(_home).replaceFirst(RegExp(r'/+$'), '');
  String compare(String s) => Platform.isWindows ? s.toLowerCase() : s;
  if (home.isNotEmpty && compare(normalized) == compare(home)) return const PortableDirectory('');
  if (home.isNotEmpty && compare(normalized).startsWith('${compare(home)}/')) {
    final relative = normalized.substring(home.length + 1);
    if (!relative.contains('\\') && !relative.split('/').contains('..')) return PortableDirectory(relative);
  }
  return PortableDirectory(normalized, platform: Platform.operatingSystem);
}

/// Unknown paths stay as hints. In particular, never probe a foreign/UNC device or share.
String? resolvePortableDirectory(PortableDirectory value) {
  if (value.platform != null && value.platform != Platform.operatingSystem) return null;
  final home = _slashes(_home).replaceFirst(RegExp(r'/+$'), '');
  if (value.platform == null && home.isEmpty) return null;
  final path = value.platform == null ? (value.path.isEmpty ? home : '$home/${value.path}') : value.path;
  if (Platform.isWindows
      ? !RegExp(r'^[A-Za-z]:/[^:*?"<>|]*$').hasMatch(path) || path.contains('\\')
      : !path.startsWith('/') || path.startsWith('//')) {
    return null;
  }
  if (path.split('/').contains('..')) return null;
  try {
    return Directory(path).existsSync() ? path.replaceAll('/', Platform.pathSeparator) : null;
  } on FileSystemException {
    return null;
  }
}

final _quotedPath = RegExp(r'^"([^"]*)"$');

/// Windows Explorer's Copy as path wraps the path in double quotes.
String unquoteWindowsPath(String path) {
  if (!Platform.isWindows) return path;
  return _quotedPath.firstMatch(path.trim())?.group(1) ?? path;
}
