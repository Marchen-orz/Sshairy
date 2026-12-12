import 'known_secrets.dart';

/// Mirrors the user-only `aiSecretFilter` setting (docs/AI.md §7). Off, text bound for AI keeps secret-like values
/// and sensitive locations are no longer refused; secrets the app itself just used stay masked either way.
abstract final class SecretFilter {
  static bool enabled = true;
}

const redactedMark = '[REDACTED]';

final _pemBegin = RegExp(r'-----BEGIN ([A-Z0-9 ]*)PRIVATE KEY-----');
final _pemEnd = RegExp(r'-----END [A-Z0-9 ]*PRIVATE KEY-----');
final _pemInline = RegExp(r'(-----BEGIN ([A-Z0-9 ]*)PRIVATE KEY-----).*?(-----END \2PRIVATE KEY-----)');
final _urlPassword = RegExp(r'\b([A-Za-z][A-Za-z0-9+.\-]*://[^\s:/@]+:)([^\s@/]+)@');
final _authScheme = RegExp(r'\b(Bearer|Basic)([ \t]+)([A-Za-z0-9._~+/=\-]{8,})', caseSensitive: false);
final _assignment = RegExp(
  r'''(?<![A-Za-z0-9_.\-])(["']?)([A-Za-z0-9_.\-]*?(?:password|passwd|passphrase|secret|token|api[_\-]?key|access[_\-]?key|private[_\-]?key|credentials?)(?:[_\-.]?(?:key|value|hash))?)\1([ \t]*(?::=|=>|[:=])[ \t]*)(?:"([^"\n]*)"|'([^'\n]*)'|([^\s"',;)}\]]+))''',
  caseSensitive: false,
);
final _flag = RegExp(
  r'''(--?(?:password|passwd|token|secret|api-key|apikey|access-key))(=|[ \t]+)([^\s"'\-$][^\s"']*)''',
  caseSensitive: false,
);
final _sqlPassword = RegExp(r"""(IDENTIFIED[ \t]+BY[ \t]+)'[^'\n]*'""", caseSensitive: false);
final _tokens = RegExp(
  r'\b(?:sk-(?:proj-|ant-)?[A-Za-z0-9_\-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|'
  r'glpat-[A-Za-z0-9_\-]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}\b|xox[abposr]-[A-Za-z0-9\-]{10,}|AIza[0-9A-Za-z_\-]{35}|'
  r'eyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})',
);
final _reference = RegExp(r'^[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+$|^(?:true|false|null|none|nil|undefined)$');
final _word = RegExp(r'^[A-Za-z_]+$');

/// Whether an assigned value is a literal worth masking rather than a type, reference or placeholder. After a bare
/// `:` a single word reads as a type or prose (`token: string`), after `=` as a value (`PASSWORD=hunter`).
bool _literal(String value, {required bool quoted, bool colon = false}) {
  if (value.length < (quoted ? 3 : 4) || value.contains(RegExp(r'\s'))) return false;
  if (RegExp(r'^(?:\$|%|\{\{|<|\*{3}|\[REDACTED)').hasMatch(value)) return false;
  if (quoted) return true;
  return !value.contains('(') && !_reference.hasMatch(value.toLowerCase()) && !(colon && _word.hasMatch(value));
}

/// Masks secret-like values line by line, keeping the rest. One instance follows private key blocks across lines.
/// Auxiliary filtering only: unknown or reshaped secrets can still pass.
final class SecretRedactor {
  int count = 0;
  bool _inKey = false;
  int _keyLines = 0;

  /// [line] has no newline. Null drops a private key body line; the first one was already shown as [redactedMark].
  String? line(String line) {
    if (!SecretFilter.enabled) return _known(line);
    var rest = line;
    if (_inKey) {
      final end = _pemEnd.firstMatch(line);
      if (end == null) {
        if (++_keyLines < 200) return null;
        _inKey = false;
      } else {
        _inKey = false;
        rest = line.substring(end.start);
      }
    }
    rest = rest.replaceAllMapped(_pemInline, (m) {
      count++;
      return '${m[1]}$redactedMark${m[3]}';
    });
    final begin = _pemBegin.allMatches(rest).lastOrNull;
    if (begin != null && rest.substring(begin.end).trim().isEmpty) {
      _inKey = true;
      _keyLines = 0;
      count++;
      return '${_values(rest.substring(0, begin.end))}\n$redactedMark';
    }
    return _values(rest);
  }

  String _known(String text) {
    final masked = knownSecrets.mask(text, redactedMark);
    count += masked.count;
    return masked.text;
  }

  String _values(String text) {
    String mark(String prefix) {
      count++;
      return '$prefix$redactedMark';
    }

    text = _known(text)
        .replaceAllMapped(_urlPassword, (m) => '${mark(m[1]!)}@')
        .replaceAllMapped(_authScheme, (m) => mark('${m[1]}${m[2]}'))
        .replaceAllMapped(_sqlPassword, (m) => "${mark('${m[1]}\'')}'")
        .replaceAllMapped(_flag, (m) => mark('${m[1]}${m[2]}'));
    text = text.replaceAllMapped(_assignment, (m) {
      final head = '${m[1]}${m[2]}${m[1]}${m[3]}';
      if (m[4] case final value? when _literal(value, quoted: true)) return '${mark('$head"')}"';
      if (m[5] case final value? when _literal(value, quoted: true)) return "${mark("$head'")}'";
      if (m[6] case final value? when _literal(value, quoted: false, colon: m[3]!.trim() == ':')) return mark(head);
      return m[0]!;
    });
    return text.replaceAllMapped(_tokens, (_) => mark(''));
  }
}

/// Masks secret-like values in [text]; [count] is how many values were replaced.
({String text, int count}) redactSecrets(String text) {
  final redactor = SecretRedactor();
  final lines = <String>[];
  for (final line in text.split('\n')) {
    if (redactor.line(line) case final shown?) lines.add(shown);
  }
  return redactor.count == 0 ? (text: text, count: 0) : (text: lines.join('\n'), count: redactor.count);
}
