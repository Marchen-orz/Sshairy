/// Pure Dart domain models and wire DTOs for Sshairy Link (docs/MOBILE.md §4).
library;

const int linkProtocolVersion = 1;
const int linkDefaultPort = 47827;
const int linkDiscoveryPort = 47828;
const int linkMaxFrameBytes = 256 * 1024;
const int linkSnapshotMaxBytes = 64 * 1024;
const int linkMonitorMaxBytes = 128 * 1024;
const int linkMaxProxyChannelsPerPeer = 8;
const linkUpdateTarget = 'app-update';

/// Per-device capabilities granted on the desktop side.
class LinkPeerPermissions {
  const LinkPeerPermissions({
    this.allowMirror = true,
    this.allowProxy = true,
    this.allowFiles = false,
    this.allowSync = true,
    this.allowApproval = true,
    this.allowAgent = false,
  });

  /// What a newly paired computer gets: nothing, and only [allowFiles] is ever offered for it.
  static const computer = LinkPeerPermissions(
    allowMirror: false,
    allowProxy: false,
    allowSync: false,
    allowApproval: false,
  );

  final bool allowMirror;
  final bool allowProxy;
  final bool allowFiles;
  final bool allowSync;
  final bool allowApproval;

  /// Lets this device mirror and control the desktop Airy Agent; off until the desktop user grants it.
  final bool allowAgent;

  LinkPeerPermissions copyWith({
    bool? allowMirror,
    bool? allowProxy,
    bool? allowFiles,
    bool? allowSync,
    bool? allowApproval,
    bool? allowAgent,
  }) => LinkPeerPermissions(
    allowMirror: allowMirror ?? this.allowMirror,
    allowProxy: allowProxy ?? this.allowProxy,
    allowFiles: allowFiles ?? this.allowFiles,
    allowSync: allowSync ?? this.allowSync,
    allowApproval: allowApproval ?? this.allowApproval,
    allowAgent: allowAgent ?? this.allowAgent,
  );

  Map<String, Object?> toJson() => {
    'allowMirror': allowMirror,
    'allowProxy': allowProxy,
    'allowFiles': allowFiles,
    'allowSync': allowSync,
    'allowApproval': allowApproval,
    'allowAgent': allowAgent,
  };

  factory LinkPeerPermissions.fromJson(Map<String, dynamic> j) => LinkPeerPermissions(
    allowMirror: j['allowMirror'] as bool? ?? true,
    allowProxy: j['allowProxy'] as bool? ?? true,
    allowFiles: j['allowFiles'] == true,
    allowSync: j['allowSync'] as bool? ?? true,
    allowApproval: j['allowApproval'] as bool? ?? true,
    allowAgent: j['allowAgent'] == true,
  );
}

/// A trusted peer stored in `link_peers.json`. Contains only public identity and preferences; never secrets.
class LinkPeer {
  const LinkPeer({
    required this.deviceId,
    required this.name,
    required this.publicKey,
    required this.pairedAt,
    this.lastSeen,
    this.lastAddress,
    this.lastPort,
    this.permissions = const LinkPeerPermissions(),
    this.alias = '',
    this.computer = false,
  });

  final String deviceId;
  final String name;

  /// Name chosen on this device; survives the peer announcing its own name again on every connection.
  final String alias;
  String get label => alias.isEmpty ? name : alias;
  final String publicKey;
  final DateTime pairedAt;
  final DateTime? lastSeen;
  final String? lastAddress;
  final int? lastPort;
  final LinkPeerPermissions permissions;

  /// Another computer that connected to this one, rather than a phone.
  final bool computer;

  LinkPeer copyWith({
    String? name,
    DateTime? lastSeen,
    String? lastAddress,
    int? lastPort,
    LinkPeerPermissions? permissions,
    String? alias,
  }) => LinkPeer(
    deviceId: deviceId,
    alias: alias?.trim() ?? this.alias,
    name: name ?? this.name,
    publicKey: publicKey,
    pairedAt: pairedAt,
    lastSeen: lastSeen ?? this.lastSeen,
    lastAddress: lastAddress ?? this.lastAddress,
    lastPort: lastPort ?? this.lastPort,
    permissions: permissions ?? this.permissions,
    computer: computer,
  );

  Map<String, Object?> toJson() => {
    'deviceId': deviceId,
    'name': name,
    if (alias.isNotEmpty) 'alias': alias,
    'publicKey': publicKey,
    'pairedAt': pairedAt.toUtc().toIso8601String(),
    if (lastSeen != null) 'lastSeen': lastSeen!.toUtc().toIso8601String(),
    if (lastAddress != null) 'lastAddress': lastAddress,
    if (lastPort != null) 'lastPort': lastPort,
    if (computer) 'computer': true,
    'permissions': permissions.toJson(),
  };

  factory LinkPeer.fromJson(Map<String, dynamic> j) {
    final id = j['deviceId'] as String? ?? '';
    final pub = j['publicKey'] as String? ?? '';
    if (id.isEmpty || pub.isEmpty) throw const FormatException('invalid peer');
    return LinkPeer(
      deviceId: id,
      name: j['name'] as String? ?? id,
      alias: j['alias'] as String? ?? '',
      publicKey: pub,
      pairedAt: DateTime.parse(j['pairedAt'] as String),
      lastSeen: j['lastSeen'] == null ? null : DateTime.parse(j['lastSeen'] as String),
      lastAddress: j['lastAddress'] as String?,
      lastPort: j['lastPort'] as int?,
      permissions: j['permissions'] is Map
          ? LinkPeerPermissions.fromJson((j['permissions'] as Map).cast<String, dynamic>())
          : const LinkPeerPermissions(),
      computer: j['computer'] == true,
    );
  }
}

/// Short-lived single-use pairing code and URI generated by the desktop host.
class LinkPairingInfo {
  const LinkPairingInfo({
    required this.code,
    required this.deviceId,
    required this.deviceName,
    required this.publicKey,
    required this.host,
    required this.port,
    required this.expiresAt,
  });

  final String code;
  final String deviceId;
  final String deviceName;
  final String publicKey;
  final String host;
  final int port;
  final DateTime expiresAt;

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  String toUri() => Uri(
    scheme: 'sshairy-link',
    host: 'pair',
    queryParameters: {
      'v': '$linkProtocolVersion',
      'h': '$host:$port',
      'id': deviceId,
      'pk': publicKey,
      'c': code,
      'n': deviceName,
    },
  ).toString();

  static LinkPairingInfo? parseUri(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'sshairy-link' || uri.host != 'pair') return null;
    final endpoint = uri.queryParameters['h'] ?? '';
    final sep = endpoint.lastIndexOf(':');
    if (sep <= 0) return null;
    final host = endpoint.substring(0, sep).trim();
    final port = int.tryParse(endpoint.substring(sep + 1));
    final code = (uri.queryParameters['c'] ?? '').trim();
    final pk = (uri.queryParameters['pk'] ?? '').trim();
    final id = (uri.queryParameters['id'] ?? '').trim();
    final name = (uri.queryParameters['n'] ?? host).trim();
    if (host.isEmpty || port == null || port < 1 || port > 65535 || code.length < 6) return null;
    return LinkPairingInfo(
      code: code,
      deviceId: id,
      deviceName: name.isEmpty ? host : name,
      publicKey: pk,
      host: host,
      port: port,
      expiresAt: DateTime.now().add(const Duration(minutes: 3)),
    );
  }
}

/// Non-sensitive LAN discovery entry advertised by a desktop instance.
class DiscoveredDesktop {
  const DiscoveredDesktop({
    required this.deviceId,
    required this.name,
    required this.address,
    required this.port,
    required this.discoveredAt,
  });

  final String deviceId;
  final String name;
  final String address;
  final int port;
  final DateTime discoveredAt;
}

/// Summary of an active desktop terminal session available for live mobile mirroring.
class LinkSessionSummary {
  const LinkSessionSummary({
    required this.sessionId,
    required this.title,
    required this.targetLabel,
    required this.isLocal,
    required this.status,
    required this.cols,
    required this.rows,
    this.hostId,
    this.shellKind,
  });

  final String sessionId;
  final String title;
  final String targetLabel;
  final bool isLocal;
  final String status;
  final int cols;
  final int rows;
  final String? hostId;
  final String? shellKind;

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'title': title,
    'targetLabel': targetLabel,
    'isLocal': isLocal,
    'status': status,
    'cols': cols,
    'rows': rows,
    if (hostId != null) 'hostId': hostId,
    if (shellKind != null) 'shellKind': shellKind,
  };

  factory LinkSessionSummary.fromJson(Map<String, dynamic> j) => LinkSessionSummary(
    sessionId: j['sessionId'] as String,
    title: j['title'] as String? ?? '',
    targetLabel: j['targetLabel'] as String? ?? '',
    isLocal: j['isLocal'] as bool? ?? false,
    status: j['status'] as String? ?? 'idle',
    cols: (j['cols'] as num?)?.toInt() ?? 80,
    rows: (j['rows'] as num?)?.toInt() ?? 24,
    hostId: j['hostId'] as String?,
    shellKind: j['shellKind'] as String?,
  );
}

/// Sanitized desktop local shell choice exposed over Link (never includes host executable paths).
class LinkLocalShellSummary {
  const LinkLocalShellSummary({required this.shellId, required this.name, required this.kind});

  final String shellId;
  final String name;
  final String kind;

  bool get isWindowsShell => kind == 'cmd' || kind == 'powershell' || kind == 'pwsh';

  Map<String, Object?> toJson() => {'shellId': shellId, 'name': name, 'kind': kind};

  factory LinkLocalShellSummary.fromJson(Map<String, dynamic> j) => LinkLocalShellSummary(
    shellId: j['shellId'] as String,
    name: j['name'] as String? ?? '',
    kind: j['kind'] as String? ?? 'unix',
  );
}

/// Sanitized desktop host metadata exposed for desktop-proxied SSH connections (no secrets).
class LinkHostSummary {
  const LinkHostSummary({
    required this.hostId,
    required this.label,
    required this.targetLabel,
    this.group = '',
    this.tags = const [],
    this.pinned = false,
  });

  final String hostId;
  final String label;
  final String targetLabel;
  final String group;
  final List<String> tags;
  final bool pinned;

  Map<String, Object?> toJson() => {
    'hostId': hostId,
    'label': label,
    'targetLabel': targetLabel,
    'group': group,
    'tags': tags,
    'pinned': pinned,
  };

  factory LinkHostSummary.fromJson(Map<String, dynamic> j) => LinkHostSummary(
    hostId: j['hostId'] as String,
    label: j['label'] as String? ?? '',
    targetLabel: j['targetLabel'] as String? ?? '',
    group: j['group'] as String? ?? '',
    tags: [
      for (final t in j['tags'] as List<dynamic>? ?? const [])
        if (t is String) t,
    ],
    pinned: j['pinned'] as bool? ?? false,
  );
}

enum LinkApprovalSource { agentAction, agentHost, mcpHost, agentLocalNotice }

/// Sanitized pending approval pushed from Desktop Airy Agent or MCP to paired mobile devices.
class LinkApprovalItem {
  const LinkApprovalItem({
    required this.approvalId,
    required this.source,
    required this.title,
    required this.target,
    this.command = '',
    this.cwd = '',
    this.detail = '',
    this.actionable = true,
    required this.createdAt,
  });

  final String approvalId;
  final LinkApprovalSource source;
  final String title;
  final String target;
  final String command;
  final String cwd;
  final String detail;

  /// False for desktop local-file picker requests that must be completed on the desktop itself.
  final bool actionable;
  final DateTime createdAt;

  Map<String, Object?> toJson() => {
    'approvalId': approvalId,
    'source': source.name,
    'title': title,
    'target': target,
    'command': command,
    'cwd': cwd,
    'detail': detail,
    'actionable': actionable,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory LinkApprovalItem.fromJson(Map<String, dynamic> j) => LinkApprovalItem(
    approvalId: j['approvalId'] as String,
    source: LinkApprovalSource.values.asNameMap()[j['source']] ?? LinkApprovalSource.agentAction,
    title: j['title'] as String? ?? '',
    target: j['target'] as String? ?? '',
    command: j['command'] as String? ?? '',
    cwd: j['cwd'] as String? ?? '',
    detail: j['detail'] as String? ?? '',
    actionable: j['actionable'] as bool? ?? true,
    createdAt: DateTime.tryParse(j['createdAt'] as String? ?? '') ?? DateTime.now().toUtc(),
  );
}

/// One row of the desktop Airy Agent timeline shown on a paired phone. Never carries command output.
class LinkAgentEntry {
  const LinkAgentEntry({
    required this.kind,
    this.text = '',
    this.target = '',
    this.command = '',
    this.state = '',
    this.id = '',
    this.capability = '',
    this.failure,
    this.exitCode,
  });

  /// `user`, `assistant` or `exec`.
  final String kind;
  final String text, target, command, state, id, capability;
  final String? failure;
  final int? exitCode;

  static const maxText = 4000, maxCommand = 1000;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'text': text.length > maxText ? text.substring(0, maxText) : text,
    'target': target,
    'command': command.length > maxCommand ? command.substring(0, maxCommand) : command,
    'state': state,
    'id': id,
    'capability': capability,
    'failure': failure,
    'exitCode': exitCode,
  };

  factory LinkAgentEntry.fromJson(Map<String, dynamic> j) => LinkAgentEntry(
    kind: j['kind'] as String? ?? 'assistant',
    text: j['text'] as String? ?? '',
    target: j['target'] as String? ?? '',
    command: j['command'] as String? ?? '',
    state: j['state'] as String? ?? '',
    id: j['id'] as String? ?? '',
    capability: j['capability'] as String? ?? '',
    failure: j['failure'] as String?,
    exitCode: j['exitCode'] as int?,
  );
}

/// Bounded read-only view of the desktop Airy Agent pushed to attached phones (docs/MOBILE.md §4).
class LinkAgentSnapshot {
  const LinkAgentSnapshot({
    this.phase = 'idle',
    this.busy = false,
    this.configured = true,
    this.error,
    this.mode = '',
    this.model = '',
    this.binding = '',
    this.canChangeMode = false,
    this.contextUsedTokens = 0,
    this.contextWindow = 0,
    this.contextReported = false,
    this.host = '',
    this.entries = const [],
    this.pausedAfter,
    this.reviewing = false,
  });

  static const maxEntries = 60;
  static const empty = LinkAgentSnapshot();

  final String phase, mode, host, model, binding;
  final bool canChangeMode, contextReported;
  final int contextUsedTokens, contextWindow;
  final bool busy, configured, reviewing;
  final int? pausedAfter;
  final String? error;
  final List<LinkAgentEntry> entries;

  Map<String, Object?> toJson() => {
    'phase': phase,
    'busy': busy,
    'configured': configured,
    'error': error,
    'mode': mode,
    'model': model,
    'binding': binding,
    'canChangeMode': canChangeMode,
    'contextUsedTokens': contextUsedTokens,
    'contextWindow': contextWindow,
    'contextReported': contextReported,
    'host': host,
    'pausedAfter': pausedAfter,
    'reviewing': reviewing,
    'entries': [
      for (final e in entries.length > maxEntries ? entries.sublist(entries.length - maxEntries) : entries) e.toJson(),
    ],
  };

  factory LinkAgentSnapshot.fromJson(Map<String, dynamic> j) => LinkAgentSnapshot(
    phase: j['phase'] as String? ?? 'idle',
    busy: j['busy'] == true,
    configured: j['configured'] != false,
    error: j['error'] as String?,
    mode: j['mode'] as String? ?? '',
    model: j['model'] as String? ?? '',
    binding: j['binding'] as String? ?? '',
    canChangeMode: j['canChangeMode'] == true,
    contextUsedTokens: j['contextUsedTokens'] as int? ?? 0,
    contextWindow: j['contextWindow'] as int? ?? 0,
    contextReported: j['contextReported'] == true,
    host: j['host'] as String? ?? '',
    pausedAfter: j['pausedAfter'] as int?,
    reviewing: j['reviewing'] == true,
    entries: [
      for (final e in j['entries'] as List<dynamic>? ?? const [])
        if (e is Map) LinkAgentEntry.fromJson(e.cast<String, dynamic>()),
    ],
  );
}

/// Non-secret configuration snapshot synced from desktop to mobile.
class LinkSyncBundle {
  const LinkSyncBundle({
    required this.hostsLibrary,
    required this.snippets,
    required this.knownHosts,
    required this.exportedAt,
    this.bookmarks = const {},
    this.bookmarkAliases = const {},
    this.hasBookmarkAliases = false,
    this.aiConfig,
  });

  final Map<String, dynamic> hostsLibrary;
  final List<Map<String, dynamic>> snippets;
  final Map<String, Map<String, String>> knownHosts;
  final DateTime exportedAt;
  final Map<String, List<String>> bookmarks;
  final Map<String, Map<String, String>> bookmarkAliases;

  /// True when the sender explicitly included `bookmarkAliases` (even if empty) so cleared aliases propagate.
  final bool hasBookmarkAliases;

  /// Non-secret Airy AI profile/endpoint configuration (never includes API keys).
  final Map<String, dynamic>? aiConfig;

  Map<String, Object?> toJson() => {
    'hostsLibrary': hostsLibrary,
    'snippets': snippets,
    'knownHosts': knownHosts,
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    if (bookmarks.isNotEmpty) 'bookmarks': bookmarks,
    if (hasBookmarkAliases || bookmarkAliases.isNotEmpty) 'bookmarkAliases': bookmarkAliases,
    if (aiConfig != null) 'aiConfig': aiConfig,
  };

  factory LinkSyncBundle.fromJson(Map<String, dynamic> j) {
    final rawKnown = j['knownHosts'] as Map? ?? const {};
    final rawBookmarks = j['bookmarks'] as Map? ?? const {};
    final hasAliases = j.containsKey('bookmarkAliases') && j['bookmarkAliases'] is Map;
    final rawBookmarkAliases = hasAliases ? j['bookmarkAliases'] as Map : const {};
    final rawAi = j['aiConfig'];
    return LinkSyncBundle(
      hostsLibrary: (j['hostsLibrary'] as Map? ?? const {}).cast<String, dynamic>(),
      snippets: [
        for (final s in j['snippets'] as List<dynamic>? ?? const [])
          if (s is Map) s.cast<String, dynamic>(),
      ],
      knownHosts: {
        for (final e in rawKnown.entries)
          if (e.key is String && e.value is Map) e.key as String: (e.value as Map).cast<String, String>(),
      },
      exportedAt: DateTime.tryParse(j['exportedAt'] as String? ?? '') ?? DateTime.now().toUtc(),
      bookmarks: {
        for (final e in rawBookmarks.entries)
          if (e.key is String && e.value is List)
            e.key as String: [
              for (final p in e.value as List)
                if (p is String && p.isNotEmpty) p,
            ],
      },
      bookmarkAliases: {
        for (final e in rawBookmarkAliases.entries)
          if (e.key is String && e.value is Map)
            e.key as String: {
              for (final a in (e.value as Map).entries)
                if (a.key is String && a.key.isNotEmpty && a.value is String && a.value.isNotEmpty)
                  a.key as String: a.value as String,
            },
      },
      hasBookmarkAliases: hasAliases,
      aiConfig: rawAi is Map ? rawAi.cast<String, dynamic>() : null,
    );
  }
}

class LinkSyncSummary {
  const LinkSyncSummary({
    required this.hostsSynced,
    required this.snippetsSynced,
    required this.knownHostsAdded,
    required this.knownHostsConflicts,
    this.bookmarksSynced = 0,
    this.credentialsImported = 0,
    this.aiSynced = false,
    this.awaitingPasswordApproval = false,
  });

  final int hostsSynced;
  final int snippetsSynced;
  final int knownHostsAdded;
  final int knownHostsConflicts;
  final int bookmarksSynced;
  final int credentialsImported;
  final bool aiSynced;
  final bool awaitingPasswordApproval;
}

/// Pending desktop confirmation created when a paired mobile peer requests saved server passwords during config sync.
class LinkPasswordSyncRequest {
  const LinkPasswordSyncRequest({
    required this.reqId,
    required this.deviceId,
    required this.peerName,
    required this.hosts,
  });

  final String reqId;
  final String deviceId;
  final String peerName;
  final List<({String id, String label})> hosts;
}

enum LinkPasswordSyncStatus { idle, awaitingDesktop, imported, declined }

/// Explicit opt-in credential payload pushed only when confirmed on the desktop UI; never written to JSON on disk.
class LinkCredentialBundle {
  const LinkCredentialBundle({this.hostPasswords = const {}, this.privateKeys = const [], this.aiApiKey});

  /// hostId -> password
  final Map<String, String> hostPasswords;

  /// Imported keys: label + PEM (+ optional passphrase)
  final List<({String label, String pem, String? passphrase})> privateKeys;

  /// Optional Airy AI model API key bound to exact destination identity.
  final ({String identity, String secret})? aiApiKey;

  bool get isEmpty => hostPasswords.isEmpty && privateKeys.isEmpty && aiApiKey == null;

  int get totalCount => hostPasswords.length + privateKeys.length + (aiApiKey != null ? 1 : 0);

  Map<String, Object?> toJson() => {
    'hostPasswords': hostPasswords,
    'privateKeys': [
      for (final k in privateKeys)
        {'label': k.label, 'pem': k.pem, if (k.passphrase != null) 'passphrase': k.passphrase},
    ],
    if (aiApiKey != null) 'aiApiKey': {'identity': aiApiKey!.identity, 'secret': aiApiKey!.secret},
  };

  factory LinkCredentialBundle.fromJson(Map<String, dynamic> j) {
    final rawAi = j['aiApiKey'];
    ({String identity, String secret})? aiKey;
    if (rawAi is Map) {
      final id = rawAi['identity'] as String? ?? '';
      final sec = rawAi['secret'] as String? ?? '';
      if (id.isNotEmpty && sec.isNotEmpty) aiKey = (identity: id, secret: sec);
    }
    return LinkCredentialBundle(
      hostPasswords: (j['hostPasswords'] as Map? ?? const {}).cast<String, String>(),
      privateKeys: [
        for (final item in j['privateKeys'] as List<dynamic>? ?? const [])
          if (item is Map)
            (
              label: item['label'] as String? ?? '',
              pem: item['pem'] as String? ?? '',
              passphrase: item['passphrase'] as String?,
            ),
      ],
      aiApiKey: aiKey,
    );
  }
}

enum LinkConnectionStatus { disconnected, connecting, connected, error }

enum LinkErrorKind {
  network,
  authFailed,
  invalidPairingCode,
  pairingExpired,
  pairingLocked,
  peerRevoked,
  permissionDenied,
  protocolError,
  channelLimit,
  hostUnavailable,
}

class LinkException implements Exception {
  const LinkException(this.kind, [this.detail = '']);

  final LinkErrorKind kind;
  final String detail;

  @override
  String toString() => 'LinkException(${kind.name}${detail.isEmpty ? '' : ': $detail'})';
}
