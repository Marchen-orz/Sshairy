/// A directory hint, not a grant to read files on the receiving device.
class PortableDirectory {
  const PortableDirectory(this.path, {this.platform});

  /// Forward-slash path relative to home, or a platform-tagged absolute path.
  final String path;
  final String? platform;

  factory PortableDirectory.fromJson(Object? raw) {
    if (raw is! Map || raw['path'] is! String || (raw['platform'] != null && raw['platform'] is! String)) {
      throw const FormatException('portable directory');
    }
    final path = raw['path'] as String;
    final platform = raw['platform'] as String?;
    if (path.length > 4096 ||
        path.runes.any((r) => r < 32 || r == 127) ||
        (platform == null && (path.startsWith('/') || path.contains('\\') || path.split('/').any((p) => p == '..')))) {
      throw const FormatException('portable directory');
    }
    return PortableDirectory(path, platform: platform);
  }

  String get id => '${platform ?? '~'}/$path';
  Map<String, Object?> toJson() => {'path': path, if (platform != null) 'platform': platform};
}
