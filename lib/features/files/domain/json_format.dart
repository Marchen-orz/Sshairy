import 'dart:convert';

final _tokens = RegExp(r'"(?:[^"\\]|\\.)*"|[{}\[\],:]|[^ \t\r\n{}\[\],:"]+');

/// Formats validated JSON without re-encoding keys, numbers or strings.
/// Returns null if the formatted output exceeds [maxLength].
String? formatEditorJson(String source, {required int maxLength}) {
  if (source.length > maxLength) return null;
  jsonDecode(source);
  final out = StringBuffer();
  var indent = 0;
  var previous = '';
  bool line() {
    if (out.length + 2 * indent + 1 > maxLength) return false;
    out
      ..writeln()
      ..write('  ' * indent);
    return true;
  }

  for (final match in _tokens.allMatches(source)) {
    final token = match[0]!;
    final closes = token == '}' || token == ']';
    if (closes) {
      indent--;
      if (previous != '{' && previous != '[' && !line()) return null;
    } else if (previous == '{' || previous == '[' || previous == ',') {
      if (!line()) return null;
    }
    out.write(token);
    if (token == '{' || token == '[') indent++;
    if (token == ':') out.write(' ');
    if (out.length > maxLength) return null;
    previous = token;
  }
  if (source.endsWith('\n') || source.endsWith('\r')) out.writeln();
  return out.length <= maxLength ? out.toString() : null;
}
