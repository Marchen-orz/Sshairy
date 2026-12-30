/// Following the shell's working directory (docs/MODULES.md §3): the shell is opened with a random marker in its
/// environment, and a read-only script finds the process that carries it. Where the server refuses the marker, the
/// connection supplies the shell's process id instead.
library;

import 'dart:math';

const directoryVariable = 'LC_SSHAIRY_SESSION';

final _token = RegExp(r'^[0-9a-f]{16}$');

/// The login shell is the session leader with a terminal whose parent lacks the marker (tmux panes and daemons
/// inherit it but fail one of the two). Only a marked program may own its foreground process group.
const _script = r'''
ids=" $(grep -lzsx "VARIABLE=TOKEN" [0-9]*/environ | cut -d/ -f1 | tr "\n" " ")"
for p in $ids; do
  s=$(cat $p/stat 2>/dev/null) || continue
  set -- ${s##*) }
  [ "$4" = "$p" ] && [ "$5" != 0 ] || continue
  case "$ids" in *" $2 "*) continue;; esac
  case "$ids" in *" $6 "*) look $p $6;; esac
  exit 0
done''';

/// The name comes from stat, as old kernels have no comm.
///
/// `inner` looks through GNU screen and tmux. Their server holds the terminal device of every client it draws on, so
/// the one holding this client's terminal is the session on screen, whatever it is called. tmux then tells which pane
/// that is. screen cannot be asked without a message popping up in the user's session, so each window is listed.
const _functions = r'''
name() {
  s=$(cat $1/stat 2>/dev/null)
  s=${s#*(}
  echo "${s%)*}"
}
front() {
  s=$(cat $1/stat 2>/dev/null) || return
  set -- ${s##*) }
  case $(name $6) in
    bash|zsh|fish|sh|dash|ksh|mksh|ash|tcsh|csh) readlink $6/cwd;;
  esac
}
inner() {
  t=$(readlink $1/fd/0) m= u= w= n=0
  for q in $(grep -lsE "^[0-9]+ \((screen[^)]*|tmux: server)\) " [0-9]*/stat | cut -d/ -f1); do
    [ $q = $1 ] && continue
    if ls -l $q/fd 2>/dev/null | grep -q " $t\$"; then m=$q; break; fi
    [ -r $q/fd ] || u="$u $q"
  done
  [ -n "$m" ] || m=${u# }
  case $m in ""|*" "*) return;; esac
  for q in $(grep -lsE "^[0-9]+ \(.*\) [A-Za-z] $m " [0-9]*/stat | cut -d/ -f1); do
    s=$(cat $q/stat 2>/dev/null) || continue
    s=${s##*) }
    [ "$(echo $s | cut -d" " -f5)" != 0 ] && w="$w $q" n=$((n+1))
  done
  case $(name $1) in tmux*)
    for q in $w; do
      s=$(tr "\0" "\n" 2>/dev/null < $q/environ | sed -n "s/^TMUX=\([^,]*\),.*/\1/p")
      [ -n "$s" ] && break
    done
    set -- $($1/exe -S "$s" list-clients \
      -F "#{client_tty} #{pane_pid} #{window_panes} #{window_zoomed_flag} #{pane_in_mode}" 2>/dev/null | grep "^$t ")
    [ -n "$5" ] || return
    w=$2 n=split
    [ "$3" = 1 ] || [ "$4" = 1 ] && [ "$5" = 0 ] && n=1;;
  esac
  echo "mux $n"
  echo "host $(uname -n)"
  echo "home $HOME"
  for q in $w; do front $q; done
}
look() {
  case $(name $2) in
    screen*|tmux*) inner $2;;
    bash|zsh|fish|sh|dash|ksh|mksh|ash|tcsh|csh) readlink $2/cwd;;
    *) [ "$1" = "$2" ] && readlink $1/cwd;;
  esac
}''';

String _query(String body) => "sh -c 'cd /proc 2>/dev/null || exit 0\n$_functions\n$body\nexit 0'";

/// Throws on a [token] that is not 16 lowercase hex digits, so nothing else can reach the command.
String directoryQuery(String token) {
  if (!_token.hasMatch(token)) throw ArgumentError.value(token, 'token');
  return _query(_script.replaceFirst('VARIABLE', directoryVariable).replaceFirst('TOKEN', token));
}

/// The same for a login shell known by its process: the directory of the shell in its terminal's foreground.
String processDirectoryQuery(int pid) => _query('p=${RangeError.checkNotNegative(pid)}\n$_processScript');

const _processScript = r'''
s=$(cat $p/stat 2>/dev/null) || exit 0
set -- ${s##*) }
[ "$4" = "$p" ] && [ "$5" != 0 ] && look $p $6''';

/// Where a lookup found the shell the user is typing into.
class ShellLocation {
  const ShellLocation(
    this._paths, {
    this.multiplexed = false,
    this.whole = false,
    this._several = false,
    this._host,
    this._home,
  });

  final List<String> _paths;
  final String? _host, _home;

  /// Several screen windows, of which only the visible prompt tells the one shown.
  final bool _several;

  /// Inside screen or tmux.
  final bool multiplexed;

  /// The shell's lines span the terminal, so its prompt can be read off the screen like an ordinary one.
  final bool whole;

  /// The directory, as far as the server alone can tell.
  String? get path => _several ? null : _paths.lastOrNull;

  /// The directory of the shell showing [prompt]: its host and folder must match one window, and no other folder.
  String? at(String? prompt) {
    if (!_several) return path;
    final match = prompt == null ? null : _prompt.firstMatch(prompt);
    if (match == null || match[1]!.split('.').first != _host?.split('.').first) return null;
    var dir = match[2]!.trimRight();
    final home = _home;
    if (home != null && (dir == '~' || dir.startsWith('~/'))) dir = '$home${dir.substring(1)}';
    final found = {
      for (final path in _paths)
        if (path == dir || !dir.contains('/') && path.split('/').last == dir) path,
    };
    return found.length == 1 ? found.single : null;
  }

  // `user@host:/full/path$ ` or `[user@host folder]$ `.
  static final _prompt = RegExp(r'[\w.-]+@([\w.-]+)[: ]([^\]\r\n]+?)\]?[#$] $');
}

ShellLocation parseDirectoryQuery(String output) {
  String? mux, host, home;
  final paths = <String>[];
  for (final line in output.split('\n').map((l) => l.trimRight())) {
    if (line.startsWith('/')) {
      paths.add(line);
    } else if (line.startsWith('mux ')) {
      mux = line.substring(4);
      paths.clear();
    } else if (line.startsWith('host ')) {
      host = line.substring(5);
    } else if (line.startsWith('home /')) {
      home = line.substring(5);
    }
  }
  final several = (int.tryParse(mux ?? '') ?? 0) > 1;
  // The last path wins over any login noise. A deleted directory is none.
  final found = several ? paths : paths.skip(max(0, paths.length - 1));
  return ShellLocation(
    [
      for (final path in found)
        if (!path.endsWith(' (deleted)')) path,
    ],
    multiplexed: mux != null,
    whole: mux != null && mux != 'split',
    several: several,
    host: host,
    home: home,
  );
}

/// The path of an OSC 7 report (`file://host/path`, percent-encoded); null for anything else.
String? parseOsc7(String uri, {bool windows = false}) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null || parsed.scheme != 'file') return null;
  final String path;
  try {
    path = Uri.decodeComponent(parsed.path);
  } on Object {
    return null;
  }
  if (windows && RegExp(r'^/[A-Za-z]:/').hasMatch(path)) {
    return path.substring(1).replaceAll('/', r'\');
  }
  return path.startsWith('/') ? path : null;
}

/// The path of a Windows Terminal / PowerShell / CMD OSC `9;9;<path>` working-directory report.
String? parseOsc9Directory(String args) {
  if (!args.startsWith('9;')) return null;
  var path = args.substring(2).trim();
  if (path.length >= 2 && path.startsWith('"') && path.endsWith('"')) {
    path = path.substring(1, path.length - 1);
  }
  if (path.isEmpty) return null;
  if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) || path.startsWith(r'\\') || path.startsWith('/')) {
    return path;
  }
  return null;
}
