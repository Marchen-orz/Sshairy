import 'dart:convert';

/// The parts of the configuration that travel through the vault (docs/WEBDAV_SYNC.md §1). Each holds items by ID;
/// [defaults] and [ai] hold a single item under [singleItem].
enum SyncSection {
  keys,
  groups,
  identities,
  hosts,
  defaults,
  snippets,
  forwards,
  bookmarks,
  knownHosts,
  settings,
  ai,
  credentials,
  localTerminals,
  localBookmarks,
  translation,
}

enum SyncCategory {
  hosts(SyncSection.hosts, linked: {SyncSection.groups, SyncSection.identities, SyncSection.defaults}),
  keys(SyncSection.keys),
  knownHosts(SyncSection.knownHosts),
  local(SyncSection.localTerminals, linked: {SyncSection.localBookmarks}),
  snippets(SyncSection.snippets),
  forwards(SyncSection.forwards),
  bookmarks(SyncSection.bookmarks),
  settings(SyncSection.settings),
  ai(SyncSection.ai, linked: {SyncSection.translation}),
  credentials(SyncSection.credentials);

  const SyncCategory(this.primary, {this.linked = const {}});
  final SyncSection primary;
  final Set<SyncSection> linked;
  Iterable<SyncSection> get sections sync* {
    yield primary;
    yield* linked;
  }

  static Set<SyncSection> sectionsOf(Iterable<SyncCategory> categories) => {for (final c in categories) ...c.sections};

  static const defaults = {hosts, keys, knownHosts, snippets, forwards, bookmarks, settings, ai};
  static const mobileDefaults = {hosts, keys, knownHosts, snippets, forwards, bookmarks, ai};
  static const mobileAvailable = {hosts, keys, knownHosts, snippets, forwards, bookmarks, settings, ai, credentials};
  static const ordinary = {...defaults, local};
}

const singleItem = '_';
const translationSettingKeys = {
  'completionTranslation',
  'completionTranslationConcurrency',
  'completionTranslationConfig',
};

/// Items by ID per section. Values are plain JSON.
typedef SyncItems = Map<String, Object?>;

class SyncContent {
  SyncContent([Map<SyncSection, SyncItems> sections = const {}, Iterable<SyncSection>? present])
    : sections = {for (final s in SyncSection.values) s: Map.of(sections[s] ?? const {})},
      present = Set.unmodifiable(present ?? SyncSection.values);

  final Map<SyncSection, SyncItems> sections;
  final Set<SyncSection> present;

  SyncItems operator [](SyncSection section) => sections[section]!;

  int count(SyncSection section) => sections[section]!.length;
  bool includes(SyncCategory category) => category.sections.any(present.contains);
  int categoryCount(SyncCategory category) => category.sections.where(present.contains).fold(0, (n, s) => n + count(s));

  SyncContent copy() => SyncContent(sections, present);

  SyncContent select(Set<SyncSection> selection) =>
      SyncContent({for (final s in present.intersection(selection)) s: this[s]}, present.intersection(selection));

  SyncContent withSections(SyncContent other) =>
      SyncContent({...sections, for (final s in other.present) s: other[s]}, {...present, ...other.present});

  Map<String, Object?> toJson() => {for (final s in present) s.name: this[s]};

  factory SyncContent.fromJson(Map<String, Object?> json) {
    final sections = <SyncSection, SyncItems>{};
    for (final MapEntry(:key, :value) in json.entries) {
      final section = SyncSection.values.where((s) => s.name == key).firstOrNull;
      if (section == null || value is! Map<String, Object?>) throw const FormatException('invalid sync section');
      sections[section] = value;
    }
    return SyncContent(sections, sections.keys);
  }

  bool sameAs(SyncContent other) => canonicalJson(toJson()) == canonicalJson(other.toJson());
}

/// JSON with map keys sorted, so equal values compare equal as strings.
String canonicalJson(Object? value) => jsonEncode(_sorted(value));

Object? _sorted(Object? value) => switch (value) {
  Map() => {for (final key in (value.keys.map((k) => '$k').toList()..sort())) key: _sorted(value[key])},
  List() => [for (final item in value) _sorted(item)],
  _ => value,
};

/// Which copy a conflict keeps.
enum SyncSide { local, remote }

/// An item changed on both sides since the last sync. A missing value means that side deleted it.
class SyncConflict {
  const SyncConflict(this.section, this.id, {this.local, this.remote, this.hasLocal = true, this.hasRemote = true});

  final SyncSection section;
  final String id;
  final Object? local, remote;
  final bool hasLocal, hasRemote;

  String get key => '${section.name}/$id';
}

class SyncMerge {
  const SyncMerge(this.content, this.conflicts, {this.fingerprintConflicts = 0});

  final SyncContent content;
  final List<SyncConflict> conflicts;

  /// Known host keys that differ between the two sides; the local one is always kept (docs/SECURITY.md §3).
  final int fingerprintConflicts;
}

/// Compares two values of one section; credentials compare by digest so the base never holds a secret.
typedef SyncProjection = Object? Function(SyncSection section, Object? value);

Object? _identity(SyncSection _, Object? value) => value;

/// Three-way merge per item (docs/WEBDAV_SYNC.md §4). Without a [base] (the first sync) an item only one side has
/// is kept and one both sides hold differently is a conflict. [base] values are already projected; [project] maps
/// local and remote values the same way. Unresolved conflicts keep the local value unless [choices] says otherwise.
SyncMerge mergeSync({
  required SyncContent? base,
  required SyncContent local,
  required SyncContent remote,
  SyncProjection project = _identity,
  Map<String, SyncSide> choices = const {},
}) {
  final result = SyncContent();
  final conflicts = <SyncConflict>[];
  var fingerprints = 0;
  for (final section in SyncSection.values) {
    final b = base?[section] ?? const <String, Object?>{};
    final l = local[section], r = remote[section];
    final out = result[section];
    if (section == SyncSection.knownHosts) {
      fingerprints += _mergeKnownHosts(b, l, r, out);
      continue;
    }
    for (final id in {...b.keys, ...l.keys, ...r.keys}) {
      final hasB = b.containsKey(id), hasL = l.containsKey(id), hasR = r.containsKey(id);
      final pb = hasB ? canonicalJson(b[id]) : null;
      final pl = hasL ? canonicalJson(project(section, l[id])) : null;
      final pr = hasR ? canonicalJson(project(section, r[id])) : null;
      bool takeLocal;
      if (pl == pr || pr == pb) {
        takeLocal = true;
      } else if (pl == pb) {
        takeLocal = false;
      } else {
        final conflict = SyncConflict(section, id, local: l[id], remote: r[id], hasLocal: hasL, hasRemote: hasR);
        conflicts.add(conflict);
        takeLocal = (choices[conflict.key] ?? SyncSide.local) == SyncSide.local;
      }
      if (takeLocal ? hasL : hasR) out[id] = takeLocal ? l[id] : r[id];
    }
  }
  return SyncMerge(result, conflicts, fingerprintConflicts: fingerprints);
}

/// Additions travel and deletions the other side did not touch travel; an existing fingerprint never changes.
int _mergeKnownHosts(SyncItems b, SyncItems l, SyncItems r, SyncItems out) {
  var conflicts = 0;
  for (final MapEntry(:key, :value) in l.entries) {
    if (r.containsKey(key) && r[key] != value) conflicts++;
    final deletedRemotely = b.containsKey(key) && !r.containsKey(key) && b[key] == value;
    if (!deletedRemotely) out[key] = value;
  }
  for (final MapEntry(:key, :value) in r.entries) {
    if (!l.containsKey(key) && !b.containsKey(key)) out[key] = value;
  }
  return conflicts;
}

/// Known host items are keyed by endpoint and key type.
String knownHostId(String endpoint, String type) => '$endpoint $type';

(String endpoint, String type)? splitKnownHostId(String id) {
  final at = id.lastIndexOf(' ');
  if (at <= 0 || at == id.length - 1) return null;
  return (id.substring(0, at), id.substring(at + 1));
}

/// Credential items are keyed by their secret store location. Host and key credentials whose owner is gone are
/// dropped (docs/WEBDAV_SYNC.md §4).
void pruneCredentials(SyncContent content, {SyncContent? removedFrom}) {
  final hosts = content[SyncSection.hosts], keys = content[SyncSection.keys];
  content[SyncSection.credentials].removeWhere((id, _) {
    final parts = id.split('/');
    if (parts.length < 3) return true;
    return switch (parts.first) {
      'host' => (removedFrom?[SyncSection.hosts].containsKey(parts[1]) ?? true) && !hosts.containsKey(parts[1]),
      'key' => (removedFrom?[SyncSection.keys].containsKey(parts[1]) ?? true) && !keys.containsKey(parts[1]),
      'ai' || 'translation' => false,
      _ => true,
    };
  });
}
