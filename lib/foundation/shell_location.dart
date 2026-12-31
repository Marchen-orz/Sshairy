/// Where a lookup found the shell the user is typing into (docs/MODULES.md §3).
class ShellLocation {
  const ShellLocation(
    this.paths, {
    this.multiplexed = false,
    this.whole = false,
    this._several = false,
    this._host,
    this._home,
  });

  /// The counterpart of [toJson]; a peer that knows nothing of screen and tmux sends the path alone.
  factory ShellLocation.fromJson(Map<String, dynamic> json) {
    final inner = json['inner'];
    if (inner is! Map) return ShellLocation([if (json['path'] case final String path) path]);
    return ShellLocation(
      List<String>.from(inner['paths'] as List),
      multiplexed: true,
      whole: inner['whole'] == true,
      several: inner['several'] == true,
      host: inner['host'] as String?,
      home: inner['home'] as String?,
    );
  }

  final List<String> paths;
  final String? _host, _home;

  /// Several screen windows, of which only the visible prompt tells the one shown.
  final bool _several;

  /// Inside screen or tmux.
  final bool multiplexed;

  /// The shell's lines span the terminal, so its prompt can be read off the screen like an ordinary one.
  final bool whole;

  /// The directory, as far as the server alone can tell.
  String? get path => _several ? null : paths.lastOrNull;

  /// For a Link peer, which has the prompt on its own screen.
  Map<String, Object?> toJson() => {
    'path': ?path,
    if (multiplexed) 'inner': {'paths': paths, 'whole': whole, 'several': _several, 'host': ?_host, 'home': ?_home},
  };

  /// The directory of the shell showing [prompt]: its host and folder must match one window, and no other folder.
  String? at(String? prompt) {
    if (!_several) return path;
    final match = prompt == null ? null : _prompt.firstMatch(prompt);
    if (match == null || match[1]!.split('.').first != _host?.split('.').first) return null;
    var dir = match[2]!.trimRight();
    final home = _home;
    if (home != null && (dir == '~' || dir.startsWith('~/'))) dir = '$home${dir.substring(1)}';
    final found = {
      for (final path in paths)
        if (path == dir || !dir.contains('/') && path.split('/').last == dir) path,
    };
    return found.length == 1 ? found.single : null;
  }

  // `user@host:/full/path$ ` or `[user@host folder]$ `.
  static final _prompt = RegExp(r'[\w.-]+@([\w.-]+)[: ]([^\]\r\n]+?)\]?[#$] $');
}
