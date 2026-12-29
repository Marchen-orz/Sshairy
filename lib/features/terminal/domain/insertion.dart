import '../../../foundation/cancellation.dart';

enum InsertResult { sent, unavailable, rejected, stale, cancelled }

class InsertPreview {
  const InsertPreview(this.target, this.text, {required this.run, this.cancellation});
  final String target, text;
  final bool run;
  final CancellationToken? cancellation;

  String get visibleText => text.runes.map((r) {
    if (!_isControl(r)) return String.fromCharCode(r);
    if (r < 32) return '^${String.fromCharCode(r + 64)}';
    if (r == 127) return '^?';
    return '<U+${r.toRadixString(16).toUpperCase()}>';
  }).join();

  /// Control characters are shown escaped, which a text field cannot round-trip.
  bool get editable => !text.runes.any(_isControl);
}

/// C0, DEL and C1 except tab and newline.
bool _isControl(int r) => (r < 32 && r != 9 && r != 10) || (r >= 127 && r <= 159);

typedef ConfirmInsert = Future<String?> Function(InsertPreview preview);

bool insertNeedsConfirmation(String text, {required bool run, required bool confirmMultiline}) =>
    run || text.runes.any(_isControl) || (confirmMultiline && text.contains('\n'));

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
    if (result == null || result.isEmpty) return InsertResult.rejected;
    approved = result;
  }
  if (cancel?.isCancelled ?? false) return InsertResult.cancelled;
  if (!current()) return InsertResult.stale;
  send(approved);
  return InsertResult.sent;
}
