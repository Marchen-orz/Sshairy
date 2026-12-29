import '../../../foundation/cancellation.dart';

enum InsertResult { sent, unavailable, rejected, stale, cancelled }

class InsertPreview {
  const InsertPreview(this.target, this.text, {required this.run, this.cancellation});
  final String target, text;
  final bool run;
  final CancellationToken? cancellation;

  String get visibleText => text.runes.map((r) {
    if (r == 10 || r == 9) return String.fromCharCode(r);
    if (r < 32) return '^${String.fromCharCode(r + 64)}';
    if (r == 127) return '^?';
    if (r >= 128 && r <= 159) return '<U+${r.toRadixString(16).toUpperCase()}>';
    return String.fromCharCode(r);
  }).join();

  /// Editable when the text contains no escaped control characters that a text field would alter.
  bool get editable => text == visibleText;
}

typedef ConfirmInsert = Future<String?> Function(InsertPreview preview);

bool insertNeedsConfirmation(String text, {required bool run, required bool confirmMultiline}) =>
    run ||
    text.runes.any((r) => (r < 32 && r != 9 && r != 10) || (r >= 127 && r <= 159)) ||
    (confirmMultiline && text.contains('\n'));

/// Approval is tied to the shell captured by the caller, never to a later connection.
Future<InsertResult> approveInsertion({
  required InsertPreview preview,
  required bool confirmMultiline,
  required bool Function() current,
  required void Function(String text) send,
  ConfirmInsert? confirm,
  CancellationToken? cancel,
}) async {
  if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
  if (!current()) return InsertResult.unavailable;
  var approved = preview.text;
  if (insertNeedsConfirmation(preview.text, run: preview.run, confirmMultiline: confirmMultiline)) {
    if (confirm == null) return InsertResult.rejected;
    final approval = confirm(preview);
    final result = cancel == null
        ? await approval
        : await Future.any([approval, cancel.whenCancelled.then<String?>((_) => null)]);
    if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
    if (!current()) return InsertResult.stale;
    if (result == null) return InsertResult.rejected;
    approved = result;
  }
  if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
  if (!current()) return InsertResult.stale;
  send(approved);
  return InsertResult.sent;
}
