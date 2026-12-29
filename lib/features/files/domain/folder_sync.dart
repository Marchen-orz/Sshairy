import '../../../foundation/file_system.dart';
import '../../../foundation/ids.dart';
import '../../../foundation/name_patterns.dart';

/// Sync direction for a folder pair. Never deletes files silently on either side.
enum SyncMode { twoWay, leftToRight, rightToLeft }

/// How two files at the same relative path are compared.
enum SyncCompareBy { sizeAndMtime, sizeOnly }

/// SFTP v3 timestamps only have 1-second resolution; allow a small window for rounding and minor clock jitter.
const syncMtimeTolerance = Duration(seconds: 2);

/// Common folders offered as one-click exclusion chips in the sync panel.
const builtinExcludedFolders = <String>[
  '.git',
  'node_modules',
  '__pycache__',
  '.venv',
  '.idea',
  '.vscode',
  '.cache',
  'dist',
  'build',
  'target',
  '.next',
  'vendor',
];

/// Folders excluded by default for a fresh sync pair. Build output folders (`dist`, `build`, `target`, `.next`,
/// `vendor`) stay unchecked by default because deploying build artifacts is a common workflow.
const defaultExcludedFolders = <String>['.git', 'node_modules', '__pycache__', '.venv', '.idea', '.vscode', '.cache'];

/// Common file types / names offered as quick exclusion suggestions.
const commonExcludedFileTypes = <String>['.log', '.tmp', '.pyc', '.DS_Store', '.swp'];

/// Exclusion rules evaluated during directory traversal so excluded folders are pruned before descending.
class SyncExclusions {
  SyncExclusions({
    List<String> builtinFolders = defaultExcludedFolders,
    List<String> customFolders = const [],
    List<String> fileTypes = const [],
  }) : builtinFolders = List.unmodifiable(_dedupe(builtinFolders.where(builtinExcludedFolders.contains))),
       customFolders = List.unmodifiable(
         _dedupe(customFolders.map(normalizeFolderPattern).where((pattern) => pattern.isNotEmpty)),
       ),
       fileTypes = List.unmodifiable(
         _dedupe(fileTypes.map(normalizeFileTypePattern).where((pattern) => pattern.isNotEmpty)),
       );

  static final defaults = SyncExclusions();

  final List<String> builtinFolders;
  final List<String> customFolders;
  final List<String> fileTypes;

  static List<String> _dedupe(Iterable<String> items) {
    final seen = <String>{};
    final out = <String>[];
    for (final item in items) {
      if (seen.add(item.toLowerCase())) out.add(item);
    }
    return out;
  }

  /// Splits comma-, semicolon-, or whitespace-separated user input into individual raw patterns.
  static List<String> splitInput(String raw) => [
    for (final part in raw.split(RegExp(r'[\s,;]+')))
      if (part.trim().isNotEmpty) part.trim(),
  ];

  /// Normalizes a folder exclusion pattern (name, glob, or relative POSIX path). Returns empty when invalid.
  static String normalizeFolderPattern(String raw) {
    var clean = raw.trim().replaceAll(r'\', '/');
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    while (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }
    if (clean.isEmpty || clean.contains('\x00')) return '';
    final segments = clean.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..')) return '';
    return clean;
  }

  /// Normalizes a file type or filename pattern.
  ///
  /// - Patterns with `*` or `?` stay as globs (e.g. `*.log`, `temp*`).
  /// - Leading-dot patterns stay as extension/dotfile rules (e.g. `.log`, `.DS_Store`).
  /// - Names containing a dot without wildcards stay exact names (e.g. `Thumbs.db`).
  /// - Bare extensions without dots become `.ext` (e.g. `log` -> `.log`).
  static String normalizeFileTypePattern(String raw) {
    final clean = raw.trim();
    if (clean.isEmpty || clean == '.' || clean == '..') return '';
    if (clean.contains('/') || clean.contains(r'\') || clean.contains('\x00')) return '';
    if (clean.contains('*') || clean.contains('?')) return clean;
    if (clean.startsWith('.')) return clean.length > 1 ? clean : '';
    if (clean.contains('.')) return clean;
    return '.$clean';
  }

  SyncExclusions copyWith({List<String>? builtinFolders, List<String>? customFolders, List<String>? fileTypes}) =>
      SyncExclusions(
        builtinFolders: builtinFolders ?? this.builtinFolders,
        customFolders: customFolders ?? this.customFolders,
        fileTypes: fileTypes ?? this.fileTypes,
      );

  SyncExclusions toggleBuiltin(String folder) {
    final next = [...builtinFolders];
    if (next.contains(folder)) {
      next.remove(folder);
    } else if (builtinExcludedFolders.contains(folder)) {
      next.add(folder);
    }
    return copyWith(builtinFolders: next);
  }

  SyncExclusions addCustomFolders(Iterable<String> patterns) =>
      copyWith(customFolders: [...customFolders, ...patterns]);

  SyncExclusions removeCustomFolder(String pattern) => copyWith(
    customFolders: [
      for (final p in customFolders)
        if (p != pattern) p,
    ],
  );

  SyncExclusions addFileTypes(Iterable<String> patterns) => copyWith(fileTypes: [...fileTypes, ...patterns]);

  SyncExclusions removeFileType(String pattern) => copyWith(
    fileTypes: [
      for (final p in fileTypes)
        if (p != pattern) p,
    ],
  );

  bool matchesDirectory(String name, String relPath) {
    final lowerName = name.toLowerCase();
    for (final builtin in builtinFolders) {
      if (lowerName == builtin.toLowerCase()) return true;
    }
    for (final pattern in customFolders) {
      if (pattern.contains('/')) {
        if (_globMatchesPath(relPath, pattern)) return true;
      } else if (nameMatchesAny(name, [pattern])) {
        return true;
      }
    }
    return false;
  }

  bool matchesFile(String name) {
    final lower = name.toLowerCase();
    for (final pattern in fileTypes) {
      if (pattern.contains('*') || pattern.contains('?')) {
        if (nameMatchesAny(name, [pattern])) return true;
      } else if (pattern.startsWith('.')) {
        final p = pattern.toLowerCase();
        if (lower == p || lower.endsWith(p)) return true;
      } else if (lower == pattern.toLowerCase()) {
        return true;
      }
    }
    return false;
  }

  static bool _globMatchesPath(String relPath, String pattern) {
    final pSegs = pattern.split('/');
    final rSegs = relPath.split('/');
    if (pSegs.length != rSegs.length) return false;
    for (var i = 0; i < pSegs.length; i++) {
      if (!nameMatchesAny(rSegs[i], [pSegs[i]])) return false;
    }
    return true;
  }

  Map<String, Object?> toJson() => {
    'builtinFolders': builtinFolders,
    'customFolders': customFolders,
    'fileTypes': fileTypes,
  };

  factory SyncExclusions.fromJson(Map<String, dynamic> json) => SyncExclusions(
    builtinFolders: json['builtinFolders'] is List
        ? (json['builtinFolders'] as List).cast<String>()
        : defaultExcludedFolders,
    customFolders: json['customFolders'] is List ? (json['customFolders'] as List).cast<String>() : const [],
    fileTypes: json['fileTypes'] is List ? (json['fileTypes'] as List).cast<String>() : const [],
  );

  @override
  bool operator ==(Object other) =>
      other is SyncExclusions &&
      _listEq(builtinFolders, other.builtinFolders) &&
      _listEq(customFolders, other.customFolders) &&
      _listEq(fileTypes, other.fileTypes);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(builtinFolders), Object.hashAll(customFolders), Object.hashAll(fileTypes));

  static bool _listEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// One side of a sync pair: either this computer (`hostId == null`) or a saved SSH host.
class SyncEndpoint {
  const SyncEndpoint({this.hostId, required this.path, this.label = ''});

  final HostId? hostId;
  final String path;
  final String label;

  bool get isLocal => hostId == null;

  static String normalizePath(String path, {required bool local}) {
    var p = path.trim();
    if (!local) {
      while (p.length > 1 && p.endsWith('/')) {
        p = p.substring(0, p.length - 1);
      }
      return p;
    }
    while (p.length > 1 && (p.endsWith('/') || p.endsWith(r'\'))) {
      if (p.length == 3 && p[1] == ':') break;
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  bool sameLocation(SyncEndpoint other) {
    if (hostId != other.hostId) return false;
    final a = normalizePath(path, local: isLocal);
    final b = normalizePath(other.path, local: other.isLocal);
    if (isLocal && (a.contains(r'\') || b.contains(r'\'))) {
      return a.replaceAll('/', r'\').toLowerCase() == b.replaceAll('/', r'\').toLowerCase();
    }
    return a == b;
  }

  SyncEndpoint copyWith({HostId? hostId, bool clearHost = false, String? path, String? label}) => SyncEndpoint(
    hostId: clearHost ? null : (hostId ?? this.hostId),
    path: path ?? this.path,
    label: label ?? this.label,
  );

  Map<String, Object?> toJson() => {
    if (hostId != null) 'hostId': hostId!.value,
    'path': path,
    if (label.isNotEmpty) 'label': label,
  };

  factory SyncEndpoint.fromJson(Map<String, dynamic> json) => SyncEndpoint(
    hostId: json['hostId'] == null ? null : HostId(json['hostId'] as String),
    path: json['path'] as String,
    label: json['label'] as String? ?? '',
  );
}

/// A saved sync directory pair with its preferred mode, comparison criterion and exclusion rules.
class FolderSyncProfile {
  const FolderSyncProfile({
    required this.id,
    required this.name,
    required this.left,
    required this.right,
    this.mode = SyncMode.twoWay,
    this.compare = SyncCompareBy.sizeAndMtime,
    required this.exclusions,
    this.lastSyncedAt,
  });

  static const maxNameLength = 120;

  final String id;
  final String name;
  final SyncEndpoint left;
  final SyncEndpoint right;
  final SyncMode mode;
  final SyncCompareBy compare;
  final SyncExclusions exclusions;
  final DateTime? lastSyncedAt;

  void validate() {
    if (id.isEmpty || name.trim().isEmpty || name.length > maxNameLength) {
      throw ArgumentError('folderSyncProfile');
    }
    if (left.path.trim().isEmpty || right.path.trim().isEmpty) {
      throw ArgumentError('folderSyncEndpoint');
    }
  }

  bool matchesEndpoints(SyncEndpoint a, SyncEndpoint b) =>
      (left.sameLocation(a) && right.sameLocation(b)) || (left.sameLocation(b) && right.sameLocation(a));

  bool matchesExactOrder(SyncEndpoint a, SyncEndpoint b) => left.sameLocation(a) && right.sameLocation(b);

  FolderSyncProfile copyWith({
    String? name,
    SyncEndpoint? left,
    SyncEndpoint? right,
    SyncMode? mode,
    SyncCompareBy? compare,
    SyncExclusions? exclusions,
    DateTime? lastSyncedAt,
  }) => FolderSyncProfile(
    id: id,
    name: name ?? this.name,
    left: left ?? this.left,
    right: right ?? this.right,
    mode: mode ?? this.mode,
    compare: compare ?? this.compare,
    exclusions: exclusions ?? this.exclusions,
    lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'left': left.toJson(),
    'right': right.toJson(),
    'mode': mode.name,
    'compare': compare.name,
    'exclusions': exclusions.toJson(),
    if (lastSyncedAt != null) 'lastSyncedAt': lastSyncedAt!.toUtc().toIso8601String(),
  };

  factory FolderSyncProfile.fromJson(Map<String, dynamic> json) {
    final profile = FolderSyncProfile(
      id: json['id'] as String,
      name: json['name'] as String,
      left: SyncEndpoint.fromJson((json['left'] as Map).cast<String, dynamic>()),
      right: SyncEndpoint.fromJson((json['right'] as Map).cast<String, dynamic>()),
      mode: SyncMode.values.where((m) => m.name == json['mode']).firstOrNull ?? SyncMode.twoWay,
      compare: SyncCompareBy.values.where((c) => c.name == json['compare']).firstOrNull ?? SyncCompareBy.sizeAndMtime,
      exclusions: json['exclusions'] is Map
          ? SyncExclusions.fromJson((json['exclusions'] as Map).cast<String, dynamic>())
          : SyncExclusions.defaults,
      lastSyncedAt: json['lastSyncedAt'] == null ? null : DateTime.parse(json['lastSyncedAt'] as String),
    );
    profile.validate();
    return profile;
  }
}

/// One scanned file or directory under a sync root.
class SyncNode {
  const SyncNode({required this.relPath, required this.segments, required this.entry});

  final String relPath;
  final List<String> segments;
  final FileEntry entry;

  bool get isDir => entry.isDir;
}

enum SyncDiffKind { leftOnly, rightOnly, leftNewer, rightNewer, conflict, typeConflict, caseConflict, unchanged }

/// [delete] removes an item from the only side that has it.
enum SyncAction { copyToRight, copyToLeft, delete, skip }

/// One item in a folder sync comparison plan.
class SyncItem {
  const SyncItem({
    required this.relPath,
    required this.segments,
    required this.isDirectory,
    this.left,
    this.right,
    required this.kind,
    required this.defaultAction,
    required this.action,
    this.protected = false,
  });

  final String relPath;
  final List<String> segments;
  final bool isDirectory;
  final FileEntry? left;
  final FileEntry? right;
  final SyncDiffKind kind;
  final SyncAction defaultAction;
  final SyncAction action;

  /// One-sided only as far as the scan could tell: links or excluded entries are involved, so never delete it.
  final bool protected;

  bool get isConflict =>
      kind == SyncDiffKind.conflict || kind == SyncDiffKind.typeConflict || kind == SyncDiffKind.caseConflict;

  bool get canCopyToRight => left != null && kind != SyncDiffKind.typeConflict && kind != SyncDiffKind.caseConflict;

  bool get canCopyToLeft => right != null && kind != SyncDiffKind.typeConflict && kind != SyncDiffKind.caseConflict;

  bool get canDelete => !protected && (kind == SyncDiffKind.leftOnly || kind == SyncDiffKind.rightOnly);

  int get transferBytes => switch (action) {
    SyncAction.copyToRight => isDirectory ? 0 : (left?.size ?? 0),
    SyncAction.copyToLeft => isDirectory ? 0 : (right?.size ?? 0),
    SyncAction.delete || SyncAction.skip => 0,
  };

  SyncItem withAction(SyncAction next) {
    if (next == SyncAction.copyToRight && !canCopyToRight) return this;
    if (next == SyncAction.copyToLeft && !canCopyToLeft) return this;
    if (next == SyncAction.delete && !canDelete) return this;
    return SyncItem(
      relPath: relPath,
      segments: segments,
      isDirectory: isDirectory,
      left: left,
      right: right,
      kind: kind,
      defaultAction: defaultAction,
      action: next,
      protected: protected,
    );
  }
}

/// Complete comparison plan between two scanned trees.
class SyncPlan {
  const SyncPlan({
    required this.items,
    this.unchanged = const [],
    required this.excludedCount,
    required this.skippedLinks,
  });

  final List<SyncItem> items;

  /// Files equal on both sides, in path order; nothing is done with them.
  final List<SyncItem> unchanged;
  final int excludedCount;
  final int skippedLinks;

  int get unchangedFiles => unchanged.length;
  int get toRightCount => items.where((i) => i.action == SyncAction.copyToRight).length;
  int get toLeftCount => items.where((i) => i.action == SyncAction.copyToLeft).length;
  int get conflictCount => items.where((i) => i.isConflict).length;
  int get unresolvedConflicts => items.where((i) => i.isConflict && i.action == SyncAction.skip).length;
  int get skippedCount => items.where((i) => i.action == SyncAction.skip).length;
  int get deleteLeftCount =>
      items.where((i) => i.action == SyncAction.delete && i.kind == SyncDiffKind.leftOnly).length;
  int get deleteRightCount =>
      items.where((i) => i.action == SyncAction.delete && i.kind == SyncDiffKind.rightOnly).length;
  int get copyCount => toRightCount + toLeftCount;
  int get deleteCount => deleteLeftCount + deleteRightCount;
  int get actionCount => copyCount + deleteCount;
  int get totalBytes => items.fold(0, (sum, i) => sum + i.transferBytes);

  /// Sets [action] on every item in [relPaths] that allows it; null restores each item's default.
  SyncPlan withActions(Set<String> relPaths, SyncAction? action) => SyncPlan(
    items: List.unmodifiable([
      for (final item in items) relPaths.contains(item.relPath) ? item.withAction(action ?? item.defaultAction) : item,
    ]),
    unchanged: unchanged,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
  );

  /// Resolves every resolvable [SyncDiffKind.conflict] item to [action] (copyToRight, copyToLeft, or skip).
  SyncPlan resolveConflicts(SyncAction action) => SyncPlan(
    items: List.unmodifiable([
      for (final item in items) item.kind == SyncDiffKind.conflict ? item.withAction(action) : item,
    ]),
    unchanged: unchanged,
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
  );
}

Set<String> _ancestors(Iterable<String> paths) => {
  for (final path in paths)
    for (var i = path.indexOf('/'); i >= 0; i = path.indexOf('/', i + 1)) path.substring(0, i),
};

/// Compares scanned [left] and [right] directory snapshots and produces an actionable [SyncPlan].
/// [leftSkipped] and [rightSkipped] are the paths each scan passed over: links and excluded entries.
SyncPlan planFolderSync({
  required Map<String, SyncNode> left,
  required Map<String, SyncNode> right,
  required SyncMode mode,
  required SyncCompareBy compare,
  required bool caseInsensitive,
  Set<String> leftSkipped = const {},
  Set<String> rightSkipped = const {},
  int excludedCount = 0,
  int skippedLinks = 0,
}) {
  final allPaths = {...left.keys, ...right.keys}.toList()..sort();

  // Detect case-insensitive path collisions when either side is Windows.
  final caseConflicts = <String>{};
  if (caseInsensitive) {
    final byLower = <String, Set<String>>{};
    for (final p in allPaths) {
      byLower.putIfAbsent(p.toLowerCase(), () => <String>{}).add(p);
    }
    for (final group in byLower.values) {
      if (group.length > 1) caseConflicts.addAll(group);
    }
  }

  // Detect file-vs-directory type mismatches so descendants under a conflicting directory are also blocked.
  final typeConflictRoots = <String>{};
  for (final p in allPaths) {
    final l = left[p];
    final r = right[p];
    if (l != null && r != null && l.isDir != r.isDir) {
      typeConflictRoots.add(p);
    }
  }
  bool underTypeConflict(String relPath) => typeConflictRoots.any((root) => relPath.startsWith('$root/'));

  // Track which missing directories contain scanned children so only empty missing directories need standalone rows;
  // parent directories of copied files are created automatically when those files run.
  final dirsWithChildrenLeft = <String>{};
  for (final node in left.values) {
    if (node.segments.length > 1) {
      for (var i = 1; i < node.segments.length; i++) {
        dirsWithChildrenLeft.add(node.segments.sublist(0, i).join('/'));
      }
    }
  }
  final dirsWithChildrenRight = <String>{};
  for (final node in right.values) {
    if (node.segments.length > 1) {
      for (var i = 1; i < node.segments.length; i++) {
        dirsWithChildrenRight.add(node.segments.sublist(0, i).join('/'));
      }
    }
  }

  final keepLeft = _ancestors(leftSkipped), keepRight = _ancestors(rightSkipped);
  // Deleting must not reach entries the plan does not show, nor act on "missing" where the other side has a link.
  bool isProtected(String path, SyncDiffKind kind) {
    final onLeft = kind == SyncDiffKind.leftOnly;
    final other = onLeft ? rightSkipped : leftSkipped;
    return (onLeft ? keepLeft : keepRight).contains(path) ||
        other.contains(path) ||
        _ancestors([path]).any(other.contains);
  }

  final items = <SyncItem>[];
  final unchanged = <SyncItem>[];

  void addOneSided(SyncNode node, SyncDiffKind kind) {
    final protected = isProtected(node.relPath, kind);
    var action = _defaultAction(kind, mode);
    if (action == SyncAction.delete && protected) action = SyncAction.skip;
    items.add(
      SyncItem(
        relPath: node.relPath,
        segments: node.segments,
        isDirectory: node.isDir,
        left: kind == SyncDiffKind.leftOnly ? node.entry : null,
        right: kind == SyncDiffKind.rightOnly ? node.entry : null,
        kind: kind,
        defaultAction: action,
        action: action,
        protected: protected,
      ),
    );
  }

  for (final p in allPaths) {
    final l = left[p];
    final r = right[p];
    final segments = (l ?? r)!.segments;

    if (caseConflicts.contains(p)) {
      items.add(
        SyncItem(
          relPath: p,
          segments: segments,
          isDirectory: (l ?? r)!.isDir,
          left: l?.entry,
          right: r?.entry,
          kind: SyncDiffKind.caseConflict,
          defaultAction: SyncAction.skip,
          action: SyncAction.skip,
        ),
      );
      continue;
    }

    if (typeConflictRoots.contains(p) || underTypeConflict(p)) {
      items.add(
        SyncItem(
          relPath: p,
          segments: segments,
          isDirectory: (l ?? r)!.isDir,
          left: l?.entry,
          right: r?.entry,
          kind: SyncDiffKind.typeConflict,
          defaultAction: SyncAction.skip,
          action: SyncAction.skip,
        ),
      );
      continue;
    }

    // Directories.
    if ((l != null && l.isDir) || (r != null && r.isDir)) {
      if (l != null && r != null) continue; // Present on both sides.
      if (l != null && dirsWithChildrenLeft.contains(p)) continue; // Non-empty dir covered by its children.
      if (r != null && dirsWithChildrenRight.contains(p)) continue;
      addOneSided((l ?? r)!, l != null ? SyncDiffKind.leftOnly : SyncDiffKind.rightOnly);
      continue;
    }

    // Regular files.
    if (l != null && r == null) {
      addOneSided(l, SyncDiffKind.leftOnly);
      continue;
    }

    if (l == null && r != null) {
      addOneSided(r, SyncDiffKind.rightOnly);
      continue;
    }

    final diff = _compareFiles(l!.entry, r!.entry, compare);
    if (diff == SyncDiffKind.unchanged) {
      unchanged.add(
        SyncItem(
          relPath: p,
          segments: segments,
          isDirectory: false,
          left: l.entry,
          right: r.entry,
          kind: diff,
          defaultAction: SyncAction.skip,
          action: SyncAction.skip,
        ),
      );
      continue;
    }
    final action = _defaultAction(diff, mode);
    items.add(
      SyncItem(
        relPath: p,
        segments: segments,
        isDirectory: false,
        left: l.entry,
        right: r.entry,
        kind: diff,
        defaultAction: action,
        action: action,
      ),
    );
  }

  // Conflicts first so they are impossible to miss, then alphabetical by relative path.
  items.sort((a, b) {
    if (a.isConflict != b.isConflict) return a.isConflict ? -1 : 1;
    return a.relPath.compareTo(b.relPath);
  });

  return SyncPlan(
    items: List.unmodifiable(items),
    unchanged: List.unmodifiable(unchanged),
    excludedCount: excludedCount,
    skippedLinks: skippedLinks,
  );
}

SyncDiffKind _compareFiles(FileEntry left, FileEntry right, SyncCompareBy compare) {
  final sameSize = left.size != null && right.size != null && left.size == right.size;
  if (compare == SyncCompareBy.sizeOnly) {
    return sameSize ? SyncDiffKind.unchanged : SyncDiffKind.conflict;
  }
  final lm = left.modified;
  final rm = right.modified;
  if (lm != null && rm != null) {
    final delta = lm.difference(rm);
    final absDelta = delta.isNegative ? -delta : delta;
    if (absDelta <= syncMtimeTolerance) {
      return sameSize ? SyncDiffKind.unchanged : SyncDiffKind.conflict;
    }
    return delta.isNegative ? SyncDiffKind.rightNewer : SyncDiffKind.leftNewer;
  }
  // Without timestamps on either side, matching sizes count as unchanged; differing sizes are a conflict.
  return sameSize ? SyncDiffKind.unchanged : SyncDiffKind.conflict;
}

SyncAction _defaultAction(SyncDiffKind kind, SyncMode mode) => switch ((mode, kind)) {
  (SyncMode.twoWay, SyncDiffKind.leftOnly || SyncDiffKind.leftNewer) => SyncAction.copyToRight,
  (SyncMode.twoWay, SyncDiffKind.rightOnly || SyncDiffKind.rightNewer) => SyncAction.copyToLeft,
  (SyncMode.twoWay, _) => SyncAction.skip,
  (SyncMode.leftToRight, SyncDiffKind.leftOnly || SyncDiffKind.leftNewer || SyncDiffKind.conflict) =>
    SyncAction.copyToRight,
  (SyncMode.leftToRight, SyncDiffKind.rightOnly) => SyncAction.delete,
  (SyncMode.leftToRight, _) => SyncAction.skip,
  (SyncMode.rightToLeft, SyncDiffKind.rightOnly || SyncDiffKind.rightNewer || SyncDiffKind.conflict) =>
    SyncAction.copyToLeft,
  (SyncMode.rightToLeft, SyncDiffKind.leftOnly) => SyncAction.delete,
  (SyncMode.rightToLeft, _) => SyncAction.skip,
};
