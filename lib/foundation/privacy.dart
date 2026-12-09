/// Pure Dart detection, segmentation and length-preserving `*` masking for Privacy Mode
/// (IPv4, IPv6, domain names, and local filesystem paths; docs/UI.md §1).
library;

/// One contiguous piece of a string: either plain text or a matched sensitive span with its `*` mask.
final class PrivacySegment {
  const PrivacySegment(this.text, {this.masked});

  final String text;
  final String? masked;

  bool get isMasked => masked != null;
  String get displayMasked => masked ?? text;
}

String _starsFor(String raw) => '*' * raw.length;

final RegExp _windowsDriveStart = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _windowsUncStart = RegExp(r'^\\\\(?!\.[\\/])[^\\\s]+\\');
final RegExp _homePathStart = RegExp(r'^~[\\/]');
final RegExp _unixLocalPathStart = RegExp(
  r'^/(?:Users|home|root|Volumes|mnt|media|storage|data|opt|var|etc|tmp|private|Applications|Library|srv|usr)(?:/|$)',
);
final RegExp _embeddedDriveSplit = RegExp(r'\s+[A-Za-z]:[\\/]');

final RegExp _quotedLocalPathPattern = RegExp(
  r'''(["'])((?:[A-Za-z]:[\\/]|\\\\(?!\.[\\/])[^\\\r\n"']+\\|~[\\/]|/(?:Users|home|root|Volumes|mnt|media|storage|data|opt|var|etc|tmp|private|Applications|Library|srv|usr)/)[^\r\n"']*)\1''',
);

final RegExp _windowsDrivePattern = RegExp(
  r'''(?<![0-9A-Za-z_])([A-Za-z]:[\\/][^\s"'<>|*?「」『』（）()【】\[\],，;；。！？!]*)''',
);

final RegExp _windowsUncPattern = RegExp(
  r'''\\\\(?!\.[\\/])[^\\\s"'<>|*?「」『』（）()【】\[\],，;；。！？!]+\\[^\s"'<>|*?「」『』（）()【】\[\],，;；。！？!]+''',
);

final RegExp _homePathPattern = RegExp(
  r'''(?<![0-9A-Za-z_/.~])(~[\\/][^\s"'<>|*?「」『』（）()【】\[\],，;；。！？!]+)''',
);

final RegExp _unixLocalPathPattern = RegExp(
  r'''(?<![0-9A-Za-z_.:@/-])(/(?:Users|home|root|Volumes|mnt|media|storage|data|opt|var|etc|tmp|private|Applications|Library|srv|usr)(?:/[^\s"'<>|*?「」『』（）()【】\[\],，;；。！？!]+)+)''',
);

final RegExp _pathContinuationChunk = RegExp(
  r'''^ +([^\s"'<>|*?「」『』（）()【】\[\],，;；。！？!&|;=]+)''',
);

final RegExp _bracketedIpv6Pattern = RegExp(r'\[([0-9A-Fa-f:.]+(?:%[0-9A-Za-z._-]+)?)\]');

final RegExp _unbracketedIpv6Pattern = RegExp(
  r'(?<![0-9A-Za-z:%])([0-9A-Fa-f:]+(?:\.[0-9]{1,3}){0,3}(?:%[0-9A-Za-z._-]+)?)(?![0-9A-Za-z:]|\.\d)',
);

final RegExp _ipv4Pattern = RegExp(r'(?<![0-9A-Za-z.])(\d{1,3}(?:\.\d{1,3}){3})(?![0-9A-Za-z]|\.\d)');

final RegExp _domainPattern = RegExp(
  r'(?<![0-9A-Za-z_.-])((?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:xn--[A-Za-z0-9-]{2,59}|[A-Za-z]{2,24}))(?![0-9A-Za-z_-]|\.[A-Za-z0-9])',
);

final RegExp _portSuffixPattern = RegExp(r'^:(\d{1,5})(?![0-9A-Za-z])');

/// Common gTLDs, internal/private TLDs, and ccTLDs that do not collide with common file extensions.
const Set<String> _standaloneDomainTlds = {
  // Generic / modern TLDs
  'com', 'net', 'org', 'io', 'co', 'ai', 'dev', 'app', 'top', 'xyz', 'site', 'online', 'cloud', 'tech', 'me',
  'info', 'biz', 'pro', 'vip', 'icu', 'fun', 'club', 'shop', 'store', 'live', 'link', 'click', 'work', 'host',
  'space', 'zone', 'network', 'systems', 'digital', 'studio', 'agency', 'design', 'media', 'news', 'blog',
  'wiki', 'page', 'world', 'life', 'today', 'email', 'chat', 'social', 'team', 'group', 'company', 'center',
  'plus', 'one', 'run', 'codes', 'tools', 'services', 'solutions', 'software', 'server', 'vpn', 'edu', 'gov',
  'mil', 'int', 'arpa', 'onion', 'box', 'cc', 'gg', 'tv', 'to', 'fm', 'ly', 'im', 'ws', 'la', 'cx', 'gs',
  'vc', 'pw', 'su', 'ac', 're', 'moe', 'cat', 'asia', 'mobi', 'name', 'tel', 'jobs', 'travel', 'museum',
  'aero', 'coop', 'wang', 'xin', 'ltd', 'ink', 'art', 'red', 'blue', 'kim', 'win', 'bid', 'loan',
  'men', 'date', 'trade', 'stream', 'download', 'review', 'party', 'science', 'racing', 'accountant',
  // Private / local / mesh network TLDs
  'local', 'lan', 'home', 'internal', 'corp', 'intranet', 'private', 'localdomain', 'tailscale',
  // Major ccTLDs (excluding collisions with common file extensions such as md/sh/py/so/rs/pl)
  'cn', 'us', 'uk', 'de', 'fr', 'jp', 'kr', 'tw', 'hk', 'sg', 'ru', 'nl', 'se', 'ch', 'au', 'ca', 'eu', 'it',
  'es', 'br', 'cz', 'fi', 'no', 'dk', 'be', 'at', 'nz', 'za', 'mx', 'in', 'id', 'vn', 'th', 'my', 'ph', 'tr',
  'ua', 'il', 'ae', 'sa', 'cl', 'ar', 'pt', 'gr', 'hu', 'ro', 'bg', 'hr', 'sk', 'si', 'lt', 'lv', 'ee', 'ie',
  'is', 'lu', 'kz', 'by', 'ge', 'am', 'az', 'uz', 'pk', 'bd', 'lk', 'np', 'mm', 'kh', 'mo', 'mn', 'ir', 'iq',
  'jo', 'lb', 'om', 'qa', 'kw', 'bh', 'eg', 'ma', 'tn', 'ng', 'ke', 'gh', 'pe', 'ec', 've', 'uy', 'bo', 'cr',
  'pa', 'do', 'gt', 'hn', 'sv', 'ni', 'cu', 'pr', 'jm', 'tt', 'bs', 'bb', 'bm', 'ky', 'vg', 'tc', 'ms', 'lc',
  'gd', 'kn', 'dm', 'sb', 'fj', 'pg', 'vu', 'ki', 'nr', 'mh', 'mp', 'gu', 'as', 'vi', 'pf', 'nc', 'ck', 'nu',
  'tk', 'ml', 'ga', 'cf', 'gq', 'li', 'fo', 'gl', 'gi', 'je', 'mc', 'sm', 'va', 'ad', 'mt', 'cy', 'al', 'ba',
  'mk', 'ag', 'bz',
};

/// Real ccTLDs / gTLDs that also commonly appear as file extensions; only accepted standalone when
/// multi-level (e.g. `api.example.sh`, `sub.host.py`), while always accepted in host context (`@`, `://`, `:port`).
const Set<String> _ambiguousFileTlds = {'md', 'sh', 'py', 'so', 'rs', 'pl', 'zip', 'mov', 'pub'};

bool _isValidIpv4(String candidate) {
  try {
    Uri.parseIPv4Address(candidate);
    return true;
  } on FormatException {
    return false;
  }
}

bool _isValidIpv6(String candidate, {required bool allowUnspecified}) {
  final zoneIndex = candidate.indexOf('%');
  final core = zoneIndex < 0 ? candidate : candidate.substring(0, zoneIndex);
  if (!core.contains(':')) return false;
  if (core == '::' && !allowUnspecified) return false;
  // Require either "::" compression or a full IPv6 colon count so timestamps (12:34:56)
  // and 6-octet MAC addresses (aa:bb:cc:dd:ee:ff) are never treated as IPv6.
  if (!core.contains('::')) {
    final colons = ':'.allMatches(core).length;
    final hasEmbeddedIpv4 = core.contains('.');
    if (hasEmbeddedIpv4 ? colons != 6 : colons != 7) return false;
  }
  try {
    Uri.parseIPv6Address(core);
    return true;
  } on FormatException {
    return false;
  }
}

bool _looksLikeStandaloneLocalPath(String trimmed) {
  if (trimmed.isEmpty || trimmed.contains('\n') || trimmed.contains('\r')) return false;
  if (trimmed.contains('&&') ||
      trimmed.contains('||') ||
      trimmed.contains(';') ||
      trimmed.contains('|') ||
      trimmed.contains('→') ||
      trimmed.contains('->')) {
    return false;
  }
  if (_embeddedDriveSplit.hasMatch(trimmed)) return false;
  if (_windowsDriveStart.hasMatch(trimmed) ||
      _windowsUncStart.hasMatch(trimmed) ||
      _homePathStart.hasMatch(trimmed)) {
    return true;
  }
  if (_unixLocalPathStart.hasMatch(trimmed)) {
    // Require at least two segments (e.g. "/Users/alice") so bare "/tmp" or "/var" isn't over-masked.
    final secondSlash = trimmed.indexOf('/', 1);
    return secondSlash > 0 && secondSlash < trimmed.length - 1;
  }
  return false;
}

int _trimTrailingPathPunctuation(String text, int start, int end) {
  var cursor = end;
  while (cursor > start + 2) {
    final ch = text.codeUnitAt(cursor - 1);
    // Keep trailing slash/backslash (e.g. "D:\" or "C:/"), strip sentence-ending punctuation.
    if (ch == 0x2E || ch == 0x3A || ch == 0x29 || ch == 0x5D || ch == 0x7D) {
      cursor--;
    } else {
      break;
    }
  }
  return cursor;
}

int _extendSpacedPath(String text, int end) {
  var cursor = end;
  while (cursor < text.length) {
    final next = _pathContinuationChunk.firstMatch(text.substring(cursor));
    if (next == null) break;
    final token = next.group(1)!;
    // Stop before a second independent path or CLI flag.
    if (_windowsDriveStart.hasMatch(token) ||
        _windowsUncStart.hasMatch(token) ||
        _homePathStart.hasMatch(token) ||
        token.startsWith('-')) {
      break;
    }
    // Only absorb a space-separated token into an unquoted path when it contains a path separator
    // (e.g. "C:\Program Files\My App\key.pem" or "C:\Users\John Doe\.ssh\id_ed25519").
    if (token.contains(r'\') || token.contains('/')) {
      cursor += next.end;
      continue;
    }
    break;
  }
  return cursor;
}

bool _isValidDomain(String text, int start, int end, String candidate) {
  if (candidate.length > 253) return false;
  final labels = candidate.split('.');
  if (labels.length < 2) return false;

  // Reject path-prefixed filenames like "/etc/app.co" or "dir/file.io", while allowing URL "://host".
  if (start > 0) {
    final prev = text.codeUnitAt(start - 1);
    if (prev == 0x2F || prev == 0x5C) {
      final isScheme = start >= 3 && text.substring(start - 3, start) == '://';
      if (!isScheme) return false;
    }
  }

  final precededByScheme = start >= 3 && text.substring(start - 3, start) == '://';
  final precededByAt = start > 0 && text.codeUnitAt(start - 1) == 0x40;
  var followedByPort = false;
  if (end < text.length && text.codeUnitAt(end) == 0x3A) {
    final portMatch = _portSuffixPattern.firstMatch(text.substring(end));
    if (portMatch != null) {
      final port = int.tryParse(portMatch.group(1)!);
      if (port != null && port >= 1 && port <= 65535) followedByPort = true;
    }
  }

  final tld = labels.last.toLowerCase();
  if (precededByScheme || precededByAt || followedByPort) {
    return true;
  }

  if (tld.startsWith('xn--')) return true;
  if (_ambiguousFileTlds.contains(tld)) {
    // Allow multi-label subdomains like "api.example.sh", reject 2-label filenames like "README.md" / "id_ed25519.pub".
    return labels.length >= 3 && !labels.first.toLowerCase().startsWith('lib');
  }
  return _standaloneDomainTlds.contains(tld);
}

/// Splits [text] into plain and sensitive segments (IPv4, IPv6, domain names, local paths) so UI
/// widgets can replace each sensitive span with equal-length `*` and overlay a soft Gaussian-blurred mosaic.
/// When [maskAll] is true, the entire non-empty string is emitted as a single masked segment.
List<PrivacySegment> splitPrivacySegments(String text, {bool maskAll = false}) {
  if (text.isEmpty) return const [];
  if (maskAll) return [PrivacySegment(text, masked: _starsFor(text))];

  // Fast-path: a standalone local path (including spaces, e.g. "C:\Program Files\My App") masks cleanly as one span.
  final trimmed = text.trim();
  if (trimmed.isNotEmpty) {
    final quote = trimmed.length >= 2 &&
            ((trimmed.startsWith('"') && trimmed.endsWith('"')) || (trimmed.startsWith("'") && trimmed.endsWith("'")))
        ? trimmed[0]
        : null;
    final core = quote != null ? trimmed.substring(1, trimmed.length - 1) : trimmed;
    if (_looksLikeStandaloneLocalPath(core)) {
      final start = text.indexOf(core);
      final end = start + core.length;
      return [
        if (start > 0) PrivacySegment(text.substring(0, start)),
        PrivacySegment(core, masked: _starsFor(core)),
        if (end < text.length) PrivacySegment(text.substring(end)),
      ];
    }
  }

  if (!text.contains('.') && !text.contains(':') && !text.contains('/') && !text.contains(r'\')) {
    return [PrivacySegment(text)];
  }

  final trimmedIsUnspecified = trimmed == '::';
  final matches = <({int start, int end, String mask})>[];

  bool overlaps(int start, int end) {
    for (final existing in matches) {
      if (start < existing.end && end > existing.start) return true;
    }
    return false;
  }

  void addMatch(int start, int end) {
    if (end <= start || overlaps(start, end)) return;
    matches.add((start: start, end: end, mask: _starsFor(text.substring(start, end))));
  }

  // 1. Local filesystem paths (quoted first, then Windows drive, UNC, home-relative, Unix local roots).
  if (text.contains(r'\') || text.contains('/')) {
    if (text.contains('"') || text.contains("'")) {
      for (final match in _quotedLocalPathPattern.allMatches(text)) {
        final inner = match.group(2)!;
        final start = match.start + 1;
        addMatch(start, start + inner.length);
      }
    }
    if (text.contains(':')) {
      for (final match in _windowsDrivePattern.allMatches(text)) {
        final extended = _extendSpacedPath(text, match.end);
        final end = _trimTrailingPathPunctuation(text, match.start, extended);
        addMatch(match.start, end);
      }
    }
    if (text.contains(r'\\')) {
      for (final match in _windowsUncPattern.allMatches(text)) {
        final extended = _extendSpacedPath(text, match.end);
        final end = _trimTrailingPathPunctuation(text, match.start, extended);
        addMatch(match.start, end);
      }
    }
    if (text.contains('~')) {
      for (final match in _homePathPattern.allMatches(text)) {
        final extended = _extendSpacedPath(text, match.end);
        final end = _trimTrailingPathPunctuation(text, match.start, extended);
        addMatch(match.start, end);
      }
    }
    if (text.contains('/')) {
      for (final match in _unixLocalPathPattern.allMatches(text)) {
        final extended = _extendSpacedPath(text, match.end);
        final end = _trimTrailingPathPunctuation(text, match.start, extended);
        addMatch(match.start, end);
      }
    }
  }

  // 2. Bracketed IPv6 literals so "[2001:db8::1]:22" keeps its brackets and port outside the masked span.
  if (text.contains('[')) {
    for (final match in _bracketedIpv6Pattern.allMatches(text)) {
      final inner = match.group(1)!;
      if (_isValidIpv6(inner, allowUnspecified: true)) {
        addMatch(match.start + 1, match.end - 1);
      }
    }
  }

  // 3. Unbracketed IPv6 literals (including IPv4-mapped addresses like "::ffff:192.0.2.1").
  if (text.contains(':')) {
    for (final match in _unbracketedIpv6Pattern.allMatches(text)) {
      final candidate = match.group(1)!;
      if (_isValidIpv6(candidate, allowUnspecified: trimmedIsUnspecified)) {
        addMatch(match.start, match.end);
      }
    }
  }

  // 4. IPv4 literals.
  if (text.contains('.')) {
    for (final match in _ipv4Pattern.allMatches(text)) {
      final candidate = match.group(1)!;
      if (_isValidIpv4(candidate)) {
        addMatch(match.start, match.end);
      }
    }
  }

  // 5. Domain names (host-context domains with any TLD + standalone domains with known TLDs).
  if (text.contains('.')) {
    for (final match in _domainPattern.allMatches(text)) {
      final candidate = match.group(1)!;
      if (_isValidDomain(text, match.start, match.end, candidate)) {
        addMatch(match.start, match.end);
      }
    }
  }

  if (matches.isEmpty) return [PrivacySegment(text)];
  matches.sort((a, b) => a.start.compareTo(b.start));

  final segments = <PrivacySegment>[];
  var cursor = 0;
  for (final match in matches) {
    if (match.start > cursor) segments.add(PrivacySegment(text.substring(cursor, match.start)));
    segments.add(PrivacySegment(text.substring(match.start, match.end), masked: match.mask));
    cursor = match.end;
  }
  if (cursor < text.length) segments.add(PrivacySegment(text.substring(cursor)));
  return segments;
}

/// Replaces every IPv4/IPv6 literal, domain name, and local path in [text] with equal-length `*`,
/// leaving surrounding usernames, ports, labels, versions, filenames and fingerprints intact.
String maskSensitiveText(String text, {bool maskAll = false}) {
  final segments = splitPrivacySegments(text, maskAll: maskAll);
  if (segments.isEmpty) return '';
  if (segments.length == 1 && !segments.first.isMasked) return text;
  final buffer = StringBuffer();
  for (final segment in segments) {
    buffer.write(segment.displayMasked);
  }
  return buffer.toString();
}

/// Returns true if [text] contains at least one IP, domain name, or local path masked by [maskSensitiveText].
bool containsSensitive(String text) => splitPrivacySegments(text).any((segment) => segment.isMasked);
