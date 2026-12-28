import 'dart:convert';
import 'dart:typed_data';

import '../../../foundation/file_system.dart';
import 'file_ops.dart';

const maxImagePreviewBytes = 16 * 1024 * 1024;
const maxMarkdownPreviewBytes = 256 * 1024;
const largeTextPreviewChunkBytes = 256 * 1024;

/// Which end of a large file is currently loaded into the read-only preview.
enum TextPreviewSlice { head, tail }

/// A bounded UTF-8 slice loaded from a remote or local file for read-only preview.
class TextPreviewData {
  const TextPreviewData({
    required this.text,
    required this.totalBytes,
    required this.shownBytes,
    required this.slice,
    required this.truncated,
  });

  final String text;
  final int totalBytes;
  final int shownBytes;
  final TextPreviewSlice slice;
  final bool truncated;
}

/// Reads at most [maxBytes] from the head or tail of [path] without downloading the whole file.
Future<TextPreviewData> readTextPreviewSlice(
  FileSystem fs,
  String path, {
  TextPreviewSlice slice = TextPreviewSlice.head,
  int maxBytes = largeTextPreviewChunkBytes,
}) async {
  final entry = await fs.stat(path);
  if (entry == null) throw const FsError(FsFailure.notFound);
  if (entry.kind != FileKind.file) throw const OpFailure('notAFile');

  final knownSize = entry.size;
  final offset = slice == TextPreviewSlice.tail && knownSize != null && knownSize > maxBytes ? knownSize - maxBytes : 0;
  final buffer = BytesBuilder(copy: false);
  var truncatedEnd = false;

  await for (final chunk in fs.read(path, offset: offset)) {
    final remaining = maxBytes - buffer.length;
    if (chunk.length >= remaining) {
      if (remaining > 0) buffer.add(chunk.sublist(0, remaining));
      truncatedEnd = chunk.length > remaining || (knownSize != null && offset + maxBytes < knownSize);
      break;
    }
    buffer.add(chunk);
  }

  final raw = buffer.takeBytes();
  final totalBytes = knownSize ?? (offset + raw.length);
  final trimmed = _trimUtf8Boundaries(raw, trimStart: offset > 0, trimEnd: truncatedEnd);

  if (trimmed.any((byte) => byte < 32 && byte != 9 && byte != 10 && byte != 13)) {
    throw const OpFailure('notUtf8Text');
  }

  final decoded = utf8.decode(trimmed, allowMalformed: true);
  final text = decoded.replaceAll('\r\n', '\n');
  final truncated = offset > 0 || truncatedEnd || trimmed.length < totalBytes;
  return TextPreviewData(
    text: text,
    totalBytes: totalBytes,
    shownBytes: trimmed.length,
    slice: slice,
    truncated: truncated,
  );
}

Uint8List _trimUtf8Boundaries(Uint8List bytes, {required bool trimStart, required bool trimEnd}) {
  var start = 0;
  var end = bytes.length;
  if (trimStart) {
    while (start < end && (bytes[start] & 0xC0) == 0x80) {
      start++;
    }
  }
  if (trimEnd && end > start) {
    var i = end - 1;
    var back = 0;
    while (i >= start && back < 3 && (bytes[i] & 0xC0) == 0x80) {
      i--;
      back++;
    }
    if (i >= start) {
      final lead = bytes[i];
      final expected = lead >= 0xF0
          ? 4
          : lead >= 0xE0
          ? 3
          : lead >= 0xC0
          ? 2
          : 1;
      if (end - i < expected) end = i;
    }
  }
  return start == 0 && end == bytes.length ? bytes : Uint8List.sublistView(bytes, start, end);
}

/// Splits [source] into viewport-friendly chunks around [targetChars] without breaking fenced code blocks.
List<String> splitMarkdownBlocks(String source, {int targetChars = 2048}) {
  if (source.isEmpty) return const [];
  if (source.length <= targetChars) return [source];

  final lines = source.split('\n');
  final blocks = <String>[];
  final buffer = StringBuffer();
  String? fence;

  void flush() {
    if (buffer.isEmpty) return;
    blocks.add(buffer.toString());
    buffer.clear();
  }

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final trimmed = line.trimLeft();
    final fenceMatch = RegExp(r'^(`{3,}|~{3,})').firstMatch(trimmed);
    if (fenceMatch != null) {
      final marker = fenceMatch.group(1)!;
      if (fence == null) {
        fence = marker;
      } else if (marker[0] == fence[0] && marker.length >= fence.length && trimmed.substring(marker.length).trim().isEmpty) {
        fence = null;
      }
    }

    final isHeading = fence == null && RegExp(r'^#{1,6}\s+').hasMatch(trimmed);
    if (fence == null && buffer.length >= targetChars) {
      if (trimmed.isEmpty) {
        flush();
        continue;
      }
      if (isHeading) flush();
    }

    if (buffer.isNotEmpty) buffer.write('\n');
    buffer.write(line);
  }
  flush();
  return blocks;
}

/// Reads an image file into memory up to [maxBytes] for in-app preview.
Future<Uint8List> readImagePreviewBytes(FileSystem fs, String path, {int maxBytes = maxImagePreviewBytes}) async {
  final entry = await fs.stat(path);
  if (entry == null) throw const FsError(FsFailure.notFound);
  if (entry.kind != FileKind.file) throw const OpFailure('notAFile');
  if ((entry.size ?? 0) > maxBytes) throw const OpFailure('imageTooLarge');

  final buffer = BytesBuilder(copy: false);
  await for (final chunk in fs.read(path)) {
    if (buffer.length + chunk.length > maxBytes) throw const OpFailure('imageTooLarge');
    buffer.add(chunk);
  }
  return buffer.takeBytes();
}
