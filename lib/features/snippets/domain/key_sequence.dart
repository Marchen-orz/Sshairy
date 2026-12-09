import 'dart:convert';

/// A malformed or oversized key sequence is rejected before any terminal input is written.
class KeySequenceFormatException implements FormatException {
  const KeySequenceFormatException(this.message, this.source, this.offset);

  @override
  final String message;
  @override
  final String source;
  @override
  final int offset;

  @override
  String toString() => '$message (at character $offset)';
}

/// Decodes the readable escape notation used by terminal QuickBars into the exact bytes sent to a shell.
List<int> decodeKeySequence(String source, {int maxBytes = 65536}) {
  void invalid(String message, int offset) => throw KeySequenceFormatException(message, source, offset);

  final bytes = <int>[];
  void append(List<int> next, int offset) {
    if (bytes.length + next.length > maxBytes) invalid('Sequence exceeds $maxBytes bytes', offset);
    bytes.addAll(next);
  }

  int hex(int codeUnit, int offset) {
    if (codeUnit >= 0x30 && codeUnit <= 0x39) return codeUnit - 0x30;
    final lower = codeUnit | 0x20;
    if (lower >= 0x61 && lower <= 0x66) return lower - 0x61 + 10;
    invalid('Expected a hexadecimal digit', offset);
    return 0;
  }

  int readHex(int index, int count, int escapeOffset) {
    if (index + count > source.length) invalid('Incomplete hexadecimal escape', escapeOffset);
    var value = 0;
    for (var i = 0; i < count; i++) {
      value = (value << 4) | hex(source.codeUnitAt(index + i), index + i);
    }
    return value;
  }

  for (var i = 0; i < source.length;) {
    final code = source.codeUnitAt(i);
    if (code != 0x5c) {
      var scalar = code;
      if (code >= 0xd800 && code <= 0xdbff) {
        if (i + 1 >= source.length) invalid('Unpaired high surrogate', i);
        final low = source.codeUnitAt(i + 1);
        if (low < 0xdc00 || low > 0xdfff) invalid('Unpaired high surrogate', i);
        scalar = 0x10000 + ((code - 0xd800) << 10) + low - 0xdc00;
        i++;
      } else if (code >= 0xdc00 && code <= 0xdfff) {
        invalid('Unexpected low surrogate', i);
      }
      final next = String.fromCharCode(scalar);
      final encoded = utf8.encode(next);
      append(encoded, i);
      i++;
      continue;
    }

    final escapeOffset = i++;
    if (i == source.length) invalid('Trailing backslash', escapeOffset);
    final kind = source.codeUnitAt(i++);
    int? byte;
    switch (kind) {
      case 0x30: // NUL or one to three octal digits.
        var value = 0;
        var digits = 0;
        var cursor = i - 1;
        while (cursor < source.length && digits < 3) {
          final unit = source.codeUnitAt(cursor);
          if (unit < 0x30 || unit > 0x37) break;
          value = (value << 3) | (unit - 0x30);
          cursor++;
          digits++;
        }
        if (value > 0xff) invalid('Octal escape exceeds one byte', escapeOffset);
        byte = value;
        i = cursor;
      case 0x61:
        byte = 0x07;
      case 0x62:
        byte = 0x08;
      case 0x65:
        byte = 0x1b;
      case 0x66:
        byte = 0x0c;
      case 0x6e:
        byte = 0x0a;
      case 0x72:
        byte = 0x0d;
      case 0x74:
        byte = 0x09;
      case 0x76:
        byte = 0x0b;
      case 0x5c:
        byte = 0x5c;
      case 0x78:
        byte = readHex(i, 2, escapeOffset);
        i += 2;
      case 0x75:
        final value = readHex(i, 4, escapeOffset);
        i += 4;
        if (value >= 0xd800 && value <= 0xdbff) {
          if (i + 6 > source.length || source.codeUnitAt(i) != 0x5c || source.codeUnitAt(i + 1) != 0x75) {
            invalid('High surrogate needs a following \\u escape', escapeOffset);
          }
          final low = readHex(i + 2, 4, i);
          if (low < 0xdc00 || low > 0xdfff) invalid('Expected a low surrogate', i);
          append(utf8.encode(String.fromCharCode(0x10000 + ((value - 0xd800) << 10) + low - 0xdc00)), escapeOffset);
          i += 6;
          continue;
        }
        if (value >= 0xdc00 && value <= 0xdfff) invalid('Unexpected low surrogate', escapeOffset);
        append(utf8.encode(String.fromCharCode(value)), escapeOffset);
        continue;
      case 0x63: // Control character, e.g. \c-c or \cc.
      case 0x6d: // Meta character, e.g. \m-x.
        final meta = kind == 0x6d;
        if (i < source.length && source.codeUnitAt(i) == 0x2d) i++;
        if (i == source.length) invalid('Incomplete ${meta ? 'meta' : 'control'} escape', escapeOffset);
        final unit = source.codeUnitAt(i++);
        if (meta) {
          if (unit < 0x20 || unit > 0x7e) invalid('Unsupported meta character', i - 1);
          // Terminals read Meta as an ESC prefix; a raw 8-bit byte is invalid UTF-8.
          append(const [0x1b], escapeOffset);
          byte = unit;
        } else {
          final upper = unit >= 0x61 && unit <= 0x7a ? unit - 0x20 : unit;
          if (upper > 0x5f || upper < 0x20) invalid('Unsupported control character', i - 1);
          byte = upper == 0x3f ? 0x7f : upper & 0x1f;
        }
      default:
        if (kind >= 0x31 && kind <= 0x37) {
          var value = kind - 0x30;
          var digits = 1;
          while (i < source.length && digits < 3) {
            final unit = source.codeUnitAt(i);
            if (unit < 0x30 || unit > 0x37) break;
            value = (value << 3) | (unit - 0x30);
            i++;
            digits++;
          }
          byte = value;
        } else {
          invalid('Unknown escape sequence', escapeOffset);
        }
    }
    if (byte! > 0xff) invalid('Escape is outside the byte range', escapeOffset);
    append([byte], escapeOffset);
  }

  if (bytes.isEmpty) invalid('Sequence cannot be empty', 0);
  return List.unmodifiable(bytes);
}

/// Writes [bytes] in the notation [decodeKeySequence] reads, keeping printable text and valid UTF-8 as is.
String encodeKeySequence(List<int> bytes) {
  String hexByte(int byte) => '\\x${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  final out = StringBuffer();
  for (var i = 0; i < bytes.length;) {
    final byte = bytes[i];
    if (byte < 0x80) {
      out.write(switch (byte) {
        0x1b => r'\e',
        0x0d => r'\r',
        0x0a => r'\n',
        0x09 => r'\t',
        0x5c => r'\\',
        < 0x20 || 0x7f => hexByte(byte),
        _ => String.fromCharCode(byte),
      });
      i++;
      continue;
    }
    final length = byte >= 0xf0 && byte <= 0xf4
        ? 4
        : byte >= 0xe0
        ? 3
        : byte >= 0xc2
        ? 2
        : 0;
    String? char;
    if (length > 0 && byte < 0xf5 && i + length <= bytes.length) {
      try {
        char = utf8.decode(bytes.sublist(i, i + length));
      } on FormatException {
        char = null;
      }
    }
    if (char == null) {
      out.write(hexByte(byte));
      i++;
    } else {
      out.write(char);
      i += length;
    }
  }
  return out.toString();
}
