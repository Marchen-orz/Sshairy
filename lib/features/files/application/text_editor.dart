import 'dart:convert';
import 'dart:typed_data';

import '../../../foundation/file_system.dart';
import '../domain/ansi_text.dart';
import 'file_ops.dart';

const maxTextEditorBytes = 2 * 1024 * 1024;
const _bom = [0xef, 0xbb, 0xbf];

/// A bounded UTF-8 document with the revision needed for a safe replacement.
class TextFileDocument {
  TextFileDocument._(this._fs, this._path, this._baseline, this.text, this._hasBom, this._crlf);

  final FileSystem _fs;
  final String _path;
  final bool _hasBom, _crlf;
  final String text;
  FileEntry _baseline;

  /// Fails with `ansiText` when only terminal codes keep the file from being edited: those are shown read-only.
  static Future<TextFileDocument> open(FileSystem fs, String path) async {
    final entry = await fs.stat(path);
    if (entry == null) throw const FsError(FsFailure.notFound);
    if (entry.kind != FileKind.file) throw const OpFailure('notAFile');
    if ((entry.size ?? 0) > maxTextEditorBytes) throw const OpFailure('textTooLarge');
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in fs.read(path)) {
      if (buffer.length + chunk.length > maxTextEditorBytes) throw const OpFailure('textTooLarge');
      buffer.add(chunk);
    }
    final bytes = buffer.takeBytes();
    final current = await fs.stat(path);
    if (current == null || !current.sameAs(entry)) throw const OpFailure('targetChanged');
    final content = textContentOf(bytes);
    if (content == TextContent.binary) throw const OpFailure('notUtf8Text');
    final String decoded;
    try {
      decoded = utf8.decode(bytes);
    } on FormatException {
      throw const OpFailure('notUtf8Text');
    }
    if (content == TextContent.ansi) throw const OpFailure('ansiText');
    final hasBom = bytes.length >= 3 && bytes[0] == _bom[0] && bytes[1] == _bom[1] && bytes[2] == _bom[2];
    final crlf = decoded.contains('\r\n') && !RegExp(r'(?<!\r)\n|\r(?!\n)').hasMatch(decoded);
    return TextFileDocument._(fs, path, entry, crlf ? decoded.replaceAll('\r\n', '\n') : decoded, hasBom, crlf);
  }

  Future<void> save(String value) async {
    final encoded = utf8.encode(_crlf ? value.replaceAll(RegExp(r'\r?\n'), '\r\n') : value);
    final bytes = _hasBom ? Uint8List.fromList([..._bom, ...encoded]) : encoded;
    if (bytes.length > maxTextEditorBytes) throw const OpFailure('textTooLarge');
    final written = await writeVerified(
      _fs,
      _path,
      Stream.value(bytes),
      expectedSize: bytes.length,
      replacing: _baseline,
      preservePermissions: true,
    );
    final current = await _fs.stat(_path);
    if (current == null || current.kind != FileKind.file || current.size != written) {
      throw const OpFailure('targetChanged');
    }
    _baseline = current;
  }
}
