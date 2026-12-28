/// Following the shell's working directory (docs/MODULES.md §3): the shell is opened with a random marker in its
/// environment, and a read-only script finds the process that carries it. Where the server refuses the marker, the
/// connection supplies the shell's process id instead.
library;

const directoryVariable = 'LC_SSHAIRY_SESSION';

final _token = RegExp(r'^[0-9a-f]{16}$');

/// The login shell is the session leader with a terminal whose parent lacks the marker (tmux panes and daemons
/// inherit it but fail one of the two). Only report a marked shell that owns the foreground process group.
const _script = r'''cd /proc 2>/dev/null || exit 0
ids=" $(grep -lzsx "VARIABLE=TOKEN" [0-9]*/environ | cut -d/ -f1 | tr "\n" " ")"
for p in $ids; do
  s=$(cat $p/stat 2>/dev/null) || continue
  set -- ${s##*) }
  [ "$4" = "$p" ] && [ "$5" != 0 ] || continue
  case "$ids" in *" $2 "*) continue;; esac
  f=$6
  if [ "$f" = "$p" ]; then
    readlink $p/cwd
    exit 0
  fi
  case "$ids" in *" $f "*) ;; *) exit 0;; esac
  case $(cat $f/comm 2>/dev/null) in
    bash|zsh|fish|sh|dash|ksh|mksh|ash|tcsh|csh) readlink $f/cwd;;
  esac
  exit 0
done''';

/// Throws on a [token] that is not 16 lowercase hex digits, so nothing else can reach the command.
String directoryQuery(String token) {
  if (!_token.hasMatch(token)) throw ArgumentError.value(token, 'token');
  return "sh -c '${_script.replaceFirst('VARIABLE', directoryVariable).replaceFirst('TOKEN', token)}'";
}

/// The same for a login shell known by its process: the directory of the shell in its terminal's foreground.
String processDirectoryQuery(int pid) => '''sh -c 'cd /proc/${RangeError.checkNotNegative(pid)} 2>/dev/null || exit 0
$_processScript\'''';

/// Runs in the login shell's /proc directory. The name comes from stat, as old kernels have no comm.
const _processScript = r'''
s=$(cat stat 2>/dev/null) || exit 0
p=${s%% *}
set -- ${s##*) }
[ "$4" = "$p" ] && [ "$5" != 0 ] || exit 0
f=$6
if [ "$f" != "$p" ]; then
  s=$(cat ../$f/stat 2>/dev/null) || exit 0
  s=${s#*(}
  case ${s%)*} in
    bash|zsh|fish|sh|dash|ksh|mksh|ash|tcsh|csh) ;;
    *) exit 0;;
  esac
fi
readlink ../$f/cwd''';

/// The last absolute path the script printed; null when it found nothing or the directory was deleted.
String? parseDirectoryQuery(String output) {
  final lines = output.split('\n').map((l) => l.trimRight()).where((l) => l.startsWith('/'));
  if (lines.isEmpty) return null;
  final path = lines.last;
  return path.endsWith(' (deleted)') ? null : path;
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
