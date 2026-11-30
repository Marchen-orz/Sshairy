import 'sync_content.dart';

/// Kept in webdav.json; the password and sync key live in the system secure store (docs/WEBDAV_SYNC.md §1).
class WebDavConfig {
  const WebDavConfig({
    this.url = '',
    this.username = '',
    this.folder = 'sshairy',
    this.autoSync = false,
    this.categories = SyncCategory.defaults,
    this.credentials = false,
    this.purgeCredentials = false,
    this.allowUnsafeWrites = false,
    this.pinnedCertificate,
    this.vault,
  });

  final String url, username, folder;
  final bool autoSync;
  final Set<SyncCategory> categories;
  Set<SyncSection> get selection => SyncCategory.sectionsOf({
    ...categories.where((c) => c != SyncCategory.credentials),
    if (credentials) SyncCategory.credentials,
  });

  /// Whether this device reads and writes the credentials section.
  final bool credentials;

  /// Credentials were turned off with "remove from the vault"; the next sync drops them there.
  final bool purgeCredentials;

  /// The user accepted that this server ignores conditional requests (docs/WEBDAV_SYNC.md §3).
  final bool allowUnsafeWrites;

  /// SHA-256 of a certificate the user chose to trust although the system does not (hex, lowercase).
  final String? pinnedCertificate;

  /// The vault this device last synced with; a different one on the server needs the user's decision.
  final String? vault;

  bool get configured => url.isNotEmpty;

  WebDavConfig copyWith({
    String? url,
    String? username,
    String? folder,
    bool? autoSync,
    Set<SyncCategory>? categories,
    bool? credentials,
    bool? purgeCredentials,
    bool? allowUnsafeWrites,
    String? Function()? pinnedCertificate,
    String? Function()? vault,
  }) => WebDavConfig(
    url: url ?? this.url,
    username: username ?? this.username,
    folder: folder ?? this.folder,
    autoSync: autoSync ?? this.autoSync,
    categories: categories ?? this.categories,
    credentials: credentials ?? this.credentials,
    purgeCredentials: purgeCredentials ?? this.purgeCredentials,
    allowUnsafeWrites: allowUnsafeWrites ?? this.allowUnsafeWrites,
    pinnedCertificate: pinnedCertificate == null ? this.pinnedCertificate : pinnedCertificate(),
    vault: vault == null ? this.vault : vault(),
  );

  Map<String, Object?> toJson() => {
    'url': url,
    'username': username,
    'folder': folder,
    'autoSync': autoSync,
    'categories': [for (final c in categories) c.name],
    'credentials': credentials,
    if (purgeCredentials) 'purgeCredentials': true,
    if (allowUnsafeWrites) 'allowUnsafeWrites': true,
    if (pinnedCertificate != null) 'pinnedCertificate': pinnedCertificate,
    if (vault != null) 'vault': vault,
  };

  factory WebDavConfig.fromJson(Map<String, Object?> json) => WebDavConfig(
    url: json['url'] as String,
    username: json['username'] as String,
    folder: json['folder'] as String,
    autoSync: json['autoSync'] as bool,
    categories: {for (final name in (json['categories'] as List).cast<String>()) SyncCategory.values.byName(name)},
    credentials: json['credentials'] as bool,
    purgeCredentials: json['purgeCredentials'] as bool? ?? false,
    allowUnsafeWrites: json['allowUnsafeWrites'] as bool? ?? false,
    pinnedCertificate: json['pinnedCertificate'] as String?,
    vault: json['vault'] as String?,
  );
}

enum WebDavUrlProblem { invalid, insecure }

/// HTTPS everywhere; plain HTTP only to this machine or a private network (docs/WEBDAV_SYNC.md §6).
WebDavUrlProblem? checkWebDavUrl(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty || uri.userInfo.isNotEmpty) return WebDavUrlProblem.invalid;
  if (uri.hasQuery || uri.hasFragment) return WebDavUrlProblem.invalid;
  if (uri.scheme == 'https') return null;
  if (uri.scheme != 'http') return WebDavUrlProblem.invalid;
  return isPrivateHost(uri.host) ? null : WebDavUrlProblem.insecure;
}

bool isPrivateHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || !h.contains('.') && !h.contains(':')) return true;
  if (h.endsWith('.local') || h.endsWith('.lan') || h.endsWith('.home.arpa')) return true;
  final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(h);
  if (v4 != null) {
    final o = [for (var i = 1; i <= 4; i++) int.parse(v4.group(i)!)];
    if (o.any((n) => n > 255)) return false;
    return o[0] == 127 ||
        o[0] == 10 ||
        (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
        (o[0] == 192 && o[1] == 168) ||
        (o[0] == 169 && o[1] == 254);
  }
  if (h.contains(':')) {
    final bare = h.replaceAll(RegExp(r'^\[|\]$'), '');
    if (bare == '::1') return true;
    return RegExp(r'^f[cd][0-9a-f]{2}:').hasMatch(bare) || RegExp(r'^fe[89ab][0-9a-f]:').hasMatch(bare);
  }
  return false;
}

/// The remote folder as clean path segments; empty or dot segments are refused.
List<String>? folderSegments(String folder) {
  final parts = folder.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  if (parts.isEmpty || parts.any((p) => p == '.' || p == '..' || p.contains('\\'))) return null;
  return parts;
}
