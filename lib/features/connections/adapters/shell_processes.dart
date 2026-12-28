/// Finds the login shells of one SSH connection by process, for servers that refuse the marker variable
/// (docs/MODULES.md §3). Read-only, and it never guesses: a shell that cannot be told apart stays unknown.
library;

/// Prints this command's ancestors, nearest first (`^ pid`), then every session leader that has a terminal
/// (`pid ppid starttime`). The parent sshd is only named by number, so a /proc mounted with hidepid still works.
const shellProcessQuery = r"""sh -c 'cd /proc 2>/dev/null || exit 0
c=$$
while [ "${c:-0}" -gt 1 ]; do
  l=$(cat $c/stat 2>/dev/null) || break
  set -- ${l##*) }
  c=$2
  echo "^ $c"
done
cat [0-9]*/stat 2>/dev/null | while read -r l; do
  p=${l%% *}
  set -- ${l##*) }
  [ "$4" = "$p" ] && [ "$5" != 0 ] && echo "$p $2 ${20}"
done
exit 0'""";

final _ancestor = RegExp(r'^\^ (\d+)$');
final _leader = RegExp(r'^(\d+) (\d+) (\d+)$');

/// The connection's login shells in the order they started; null when the output does not name any ancestor, as on
/// a server without /proc.
List<int>? parseShellProcesses(String output) {
  final ancestors = <int>[], leaders = <({int pid, int parent, int start})>[];
  for (final line in output.split('\n').map((l) => l.trim())) {
    if (_ancestor.firstMatch(line) case final m?) {
      ancestors.add(int.parse(m[1]!));
    } else if (_leader.firstMatch(line) case final m?) {
      leaders.add((pid: int.parse(m[1]!), parent: int.parse(m[2]!), start: int.parse(m[3]!)));
    }
  }
  if (ancestors.isEmpty) return null;
  // The nearest ancestor with a terminal below it is the sshd of this connection. Process 1 also has consoles.
  for (final a in ancestors.where((a) => a > 1)) {
    final own = leaders.where((l) => l.parent == a).toList();
    if (own.isEmpty) continue;
    own.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.pid.compareTo(b.pid));
    return [for (final l in own) l.pid];
  }
  return const [];
}

/// Matches the shells opened on one connection with its processes. The server starts them in the order their
/// requests arrive, so the unmatched ones pair up in order when there are equally many on both sides.
class ShellProcesses {
  /// Open shells in the order they started, with their process once known.
  final _open = <Object, int?>{};

  /// Processes already matched, kept past their shell's end: one that outlives it must not pass for another shell.
  final _matched = <int>{};
  var _revision = 0;

  void opened(Object shell) {
    _open[shell] = null;
    _revision++;
  }

  void closed(Object shell) {
    if (!_open.containsKey(shell)) return;
    _open.remove(shell);
    _revision++;
  }

  /// The process of [shell]; [list] runs [shellProcessQuery]. Null while it is unknown.
  Future<int?> find(Object shell, Future<String> Function() list) async {
    if (_open[shell] case final known?) return known;
    if (!_open.containsKey(shell)) return null;
    final revision = _revision;
    final running = parseShellProcesses(await list());
    // A shell opened or closed meanwhile makes the counts below meaningless; the next lookup tries again.
    if (running == null || revision != _revision) return _open[shell];
    _matched.retainAll(running);
    final waiting = [
      for (final e in _open.entries)
        if (e.value == null) e.key,
    ];
    final free = running.where((pid) => !_matched.contains(pid)).toList();
    if (waiting.length != free.length) return _open[shell];
    for (final (i, s) in waiting.indexed) {
      _open[s] = free[i];
      _matched.add(free[i]);
    }
    return _open[shell];
  }
}
