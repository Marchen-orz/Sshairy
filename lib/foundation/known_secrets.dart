/// In-memory copies of the secrets the app has just used to authenticate, so text bound for AI that repeats one
/// can be withheld. Nothing here is persisted, logged or enumerated from the credential store.
final class KnownSecrets {
  KnownSecrets({this.capacity = 32, this.ttl = const Duration(hours: 1), DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final int capacity;
  final Duration ttl;
  final DateTime Function() _now;
  final _used = <String, DateTime>{};

  /// Values shorter than 6 characters would hide ordinary words, so they are not matched.
  void remember(String value) {
    if (value.length < 6 || value.length > 4096 || value.trim().isEmpty) return;
    _used.remove(value);
    _used[value] = _now();
    while (_used.length > capacity) {
      _used.remove(_used.keys.first);
    }
  }

  bool foundIn(String text) {
    if (_used.isEmpty || text.length < 6) return false;
    final oldest = _now().subtract(ttl);
    _used.removeWhere((_, used) => used.isBefore(oldest));
    return _used.keys.any(text.contains);
  }

  /// Replaces every occurrence of a remembered value with [mark]; [count] is how many were replaced.
  ({String text, int count}) mask(String text, String mark) {
    if (!foundIn(text)) return (text: text, count: 0);
    var count = 0;
    for (final value in _used.keys.toList()..sort((a, b) => b.length - a.length)) {
      text = text.replaceAllMapped(value, (_) {
        count++;
        return mark;
      });
    }
    return (text: text, count: count);
  }

  void clear() => _used.clear();
}

/// The process-wide registry; [Secret.use] feeds it.
final knownSecrets = KnownSecrets();
