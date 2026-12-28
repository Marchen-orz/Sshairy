/// Text styles set by terminal escape codes. [fg] and [bg] are palette indexes 0–15, or `0x1000000 | rgb`.
typedef AnsiStyle = ({int? fg, int? bg, bool bold, bool dim, bool italic, bool underline, bool inverse});

const AnsiStyle plainAnsi = (
  fg: null,
  bg: null,
  bold: false,
  dim: false,
  italic: false,
  underline: false,
  inverse: false,
);

/// What a file's bytes hold: text that can be edited, text with terminal codes to show read-only, or neither.
enum TextContent { plain, ansi, binary }

TextContent textContentOf(Iterable<int> bytes) {
  var ansi = false;
  for (final byte in bytes) {
    if (byte >= 32 || byte == 9 || byte == 10 || byte == 13) continue;
    // Bell, backspace, form feed and escape.
    if (byte != 7 && byte != 8 && byte != 12 && byte != 27) return TextContent.binary;
    ansi = true;
  }
  return ansi ? TextContent.ansi : TextContent.plain;
}

// A CSI sequence, an OSC one (a title or link, up to its end or the line's), any other escape, or a lone control.
final _code = RegExp(
  '\x1b(?:\\[([0-?]*)[ -/]*([@-~])|\\][^\x07\x1b\\n]*(?:\x07|\x1b\\\\)?|[ -/]*[0-Z\\\\^-~])|[\x07\x08\x0c\x1b]',
);

/// Splits [source] into runs of one style each, leaving every terminal code out of the text.
List<(String, AnsiStyle)> parseAnsi(String source) {
  final runs = <(String, AnsiStyle)>[];
  final text = StringBuffer();
  var style = plainAnsi, at = 0;
  void flush() {
    if (text.isEmpty) return;
    runs.add((text.toString(), style));
    text.clear();
  }

  for (final code in _code.allMatches(source)) {
    text.write(source.substring(at, code.start));
    at = code.end;
    if (code[2] != 'm') continue;
    final next = _apply(style, code[1]!);
    if (next == style) continue;
    flush();
    style = next;
  }
  text.write(source.substring(at));
  flush();
  return runs;
}

AnsiStyle _apply(AnsiStyle style, String parameters) {
  var (:fg, :bg, :bold, :dim, :italic, :underline, :inverse) = style;
  final codes = [for (final p in parameters.split(RegExp('[;:]'))) p.isEmpty ? 0 : int.tryParse(p) ?? -1];
  for (var i = 0; i < codes.length; i++) {
    switch (codes[i]) {
      case 0:
        (:fg, :bg, :bold, :dim, :italic, :underline, :inverse) = plainAnsi;
      case 1:
        bold = true;
      case 2:
        dim = true;
      case 3:
        italic = true;
      case 4:
        underline = true;
      case 7:
        inverse = true;
      case 22:
        bold = dim = false;
      case 23:
        italic = false;
      case 24:
        underline = false;
      case 27:
        inverse = false;
      case final c when c >= 30 && c <= 37:
        fg = c - 30;
      case final c when c >= 90 && c <= 97:
        fg = c - 82;
      case 39:
        fg = null;
      case final c when c >= 40 && c <= 47:
        bg = c - 40;
      case final c when c >= 100 && c <= 107:
        bg = c - 92;
      case 49:
        bg = null;
      case final c when c == 38 || c == 48:
        final int? color;
        if (i + 2 < codes.length && codes[i + 1] == 5) {
          color = _indexed(codes[i + 2]);
          i += 2;
        } else if (i + 4 < codes.length && codes[i + 1] == 2) {
          color = 0x1000000 | (codes[i + 2] & 255) << 16 | (codes[i + 3] & 255) << 8 | codes[i + 4] & 255;
          i += 4;
        } else {
          i = codes.length;
          break;
        }
        c == 38 ? fg = color : bg = color;
    }
  }
  return (fg: fg, bg: bg, bold: bold, dim: dim, italic: italic, underline: underline, inverse: inverse);
}

/// The 256-color table: the palette, a 6×6×6 cube, then grays.
int? _indexed(int n) {
  if (n < 0 || n > 255) return null;
  if (n < 16) return n;
  if (n >= 232) return 0x1000000 | (8 + (n - 232) * 10) * 0x010101;
  int level(int v) => v == 0 ? 0 : 55 + v * 40;
  final c = n - 16;
  return 0x1000000 | level(c ~/ 36) << 16 | level(c ~/ 6 % 6) << 8 | level(c % 6);
}
