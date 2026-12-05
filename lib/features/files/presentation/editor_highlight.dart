import 'package:flutter/material.dart';

import '../domain/open_with.dart';

const _doubleQuoted = r'"(?:[^"\\\r\n]|\\[^\r\n])*"?';
const _singleQuoted = r"'(?:[^'\\\r\n]|\\[^\r\n])*'?";
const _keywords =
    r'\b(?:abstract|as|async|await|bool|break|case|catch|class|const|continue|def|defer|do|elif|else|enum|'
    r'export|extends|false|False|final|finally|fn|for|from|func|function|if|implements|import|in|interface|let|match|'
    r'new|None|null|package|pass|private|public|raise|return|self|static|struct|switch|then|throw|true|True|try|type|'
    r'var|void|while|with|yield)\b';
// Digits inside a word or after a dot (TLSv1.2, 127.0.0.1) belong to the word or the dotted number before them.
const _number = r'(?<![\w.])(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)*(?:[eE][+-]?\d+)?)\b';
const _blockComment = r'/\*[\s\S]*?(?:\*/|$)';
const _hashComment = r'#[^\r\n]*';

RegExp _lexer(String comment, String string, String keyword, {bool ignoreCase = false}) => RegExp(
  '(?<comment>$comment)|(?<string>$string)|(?<keyword>$keyword)|(?<number>$_number)',
  caseSensitive: !ignoreCase,
  multiLine: true,
);

final _code = _lexer('$_blockComment|//[^\\r\\n]*', '$_doubleQuoted|$_singleQuoted', _keywords);
final _shell = _lexer(_hashComment, '$_doubleQuoted|$_singleQuoted', _keywords);
final _python = _lexer(
  _hashComment,
  r'''"""[\s\S]*?(?:"""|$)|\x27\x27\x27[\s\S]*?(?:\x27\x27\x27|$)|'''
  '$_doubleQuoted|$_singleQuoted',
  _keywords,
);
final _settings = _lexer(
  _hashComment,
  '$_doubleQuoted|$_singleQuoted',
  r'^[ \t]*[\w.-]+(?=[ \t]*[:=])|\b(?:true|false|null)\b',
);
final _json = _lexer('$_blockComment|//[^\\r\\n]*', _doubleQuoted, r'\b(?:true|false|null)\b');
final _markup = _lexer(r'<!--[\s\S]*?(?:-->|$)', '$_doubleQuoted|$_singleQuoted', r'</?[\w:-]+');
final _sql = _lexer(
  '$_blockComment|--[^\\r\\n]*',
  '$_doubleQuoted|$_singleQuoted',
  r'\b(?:select|insert|update|delete|into|values|set|from|where|group|order|by|join|on|as|limit|offset|'
      r'create|alter|drop|table|view|and|or|not|null|case|when|then|else|end|distinct|with|union)\b',
  ignoreCase: true,
);

RegExp? _language(String key) => switch (key) {
  'ext:json' || 'ext:jsonc' => _json,
  'ext:yaml' ||
  'ext:yml' ||
  'ext:toml' ||
  'ext:ini' ||
  'ext:cfg' ||
  'ext:conf' ||
  'ext:env' ||
  'name:.env' => _settings,
  'ext:py' => _python,
  'ext:sh' ||
  'ext:bash' ||
  'ext:zsh' ||
  'ext:fish' ||
  'ext:ps1' ||
  'ext:rb' ||
  'name:.bashrc' ||
  'name:.zshrc' ||
  'name:.bash_profile' ||
  'name:.profile' ||
  'name:dockerfile' ||
  'name:makefile' ||
  'name:containerfile' => _shell,
  'ext:html' || 'ext:htm' || 'ext:xml' => _markup,
  'ext:sql' => _sql,
  'ext:js' ||
  'ext:jsx' ||
  'ext:mjs' ||
  'ext:cjs' ||
  'ext:ts' ||
  'ext:tsx' ||
  'ext:dart' ||
  'ext:go' ||
  'ext:rs' ||
  'ext:java' ||
  'ext:kt' ||
  'ext:swift' ||
  'ext:c' ||
  'ext:cpp' ||
  'ext:h' ||
  'ext:hpp' ||
  'ext:cs' ||
  'ext:css' ||
  'ext:scss' ||
  'ext:php' => _code,
  _ when key.startsWith('name:.env.') => _settings,
  _ => null,
};

/// A plain text controller with visual styles for code and the active find result.
class EditorTextController extends TextEditingController {
  EditorTextController(String name, {required super.text}) : _lexer = _language(fileTypeKey(name));

  final RegExp? _lexer;
  String? _parsed;
  List<RegExpMatch> _tokens = const [];
  TextRange? _match;

  set searchMatch(TextRange? next) {
    if (_match == next) return;
    _match = next;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    if (withComposing && value.isComposingRangeValid && !value.composing.isCollapsed) {
      return super.buildTextSpan(context: context, style: style, withComposing: true);
    }
    final source = text;
    if (_parsed != source) {
      _parsed = source;
      // shortcut: bound rich-text layout cost until the editor renders only visible lines.
      _tokens = source.length <= 96 * 1024 ? _lexer?.allMatches(source).take(4001).toList() ?? const [] : const [];
      if (_tokens.length > 4000) _tokens = const [];
    }
    final match = _match;
    final scheme = Theme.of(context).colorScheme;
    final spans = <TextSpan>[];
    void span(int start, int end, Color? color, {bool active = false}) {
      if (start == end) return;
      spans.add(
        TextSpan(
          text: source.substring(start, end),
          style: active
              ? TextStyle(backgroundColor: scheme.primaryContainer, color: scheme.onPrimaryContainer)
              : color == null
              ? null
              : TextStyle(color: color),
        ),
      );
    }

    void add(int start, int end, [Color? color]) {
      if (match == null || match.end > source.length || match.start >= end || match.end <= start) {
        span(start, end, color);
        return;
      }
      final from = match.start.clamp(start, end), to = match.end.clamp(start, end);
      span(start, from, color);
      span(from, to, color, active: true);
      span(to, end, color);
    }

    var start = 0;
    for (final token in _tokens) {
      add(start, token.start);
      add(token.start, token.end, switch (token) {
        _ when token.namedGroup('comment') != null => scheme.onSurfaceVariant,
        _ when token.namedGroup('string') != null => scheme.tertiary,
        _ when token.namedGroup('keyword') != null => scheme.primary,
        _ => scheme.secondary,
      });
      start = token.end;
    }
    add(start, source.length);
    return TextSpan(style: style, children: spans);
  }
}
