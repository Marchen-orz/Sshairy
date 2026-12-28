import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show ImageDescriptor, ImmutableBuffer;

import '../../../foundation/file_system.dart';
import '../domain/ansi_text.dart';
import 'file_ops.dart';

const maxImagePreviewBytes = 16 * 1024 * 1024;

/// Decoded images take four bytes a pixel, however small the file: 256 MB at this limit.
const maxImagePreviewPixels = 64 * 1000 * 1000;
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

  if (textContentOf(trimmed) == TextContent.binary) throw const OpFailure('notUtf8Text');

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

/// Why an image is left to the system app when no program was picked for it.
const notPreviewableImage = {'imageTooLarge', 'imageTooManyPixels', 'imageUnsupported'};

/// Reads an image file into memory up to [maxBytes] for in-app preview; `imageUnsupported` when it is not one the
/// preview can decode, `imageTooManyPixels` when decoding it would take too much memory.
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
  final bytes = buffer.takeBytes();
  final int pixels;
  try {
    // Reads the header only.
    final data = await ImmutableBuffer.fromUint8List(bytes);
    final image = await ImageDescriptor.encoded(data);
    pixels = image.width * image.height;
    image.dispose();
    data.dispose();
  } on Object {
    throw const OpFailure('imageUnsupported');
  }
  if (pixels > maxImagePreviewPixels) throw const OpFailure('imageTooManyPixels');
  return bytes;
}
