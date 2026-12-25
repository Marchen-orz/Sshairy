import 'package:xterm2/xterm.dart';

/// Keeps a mouse drag's starting cell fixed in the buffer.
///
/// xterm2 remembers where a drag began as a viewport position and maps it through the current scroll on every
/// update, so when the view scrolls during the drag (edge auto-scroll, the wheel, new output) the start slides with
/// it and the first rows drop out of the selection. While [press] lasts, this replaces that moving start with the
/// cell the drag opened on.
///
/// It also lets a held finger select by character ([hold], [extendHold]), where xterm2 only grows by whole words.
class PinnedDragController extends TerminalController {
  PinnedDragController(this._buffer);

  final Buffer Function() _buffer;
  var _pressed = false, _extending = false;
  CellAnchor? _start, _end;

  void press() {
    _forget();
    _pressed = true;
  }

  /// Marks the cell under a held finger, where [extendHold] starts from.
  void hold(CellOffset cell) {
    release();
    final buffer = _buffer();
    _start = buffer.createAnchorFromOffset(_cellStart(buffer, cell));
    _end = buffer.createAnchorFromOffset(_cellEnd(buffer, cell));
  }

  /// Selects from the held cell through [cell]. Until [release], xterm2's own word selection is ignored.
  void extendHold(CellOffset cell) {
    final start = _start, end = _end;
    if (start == null || end == null || !start.attached || !end.attached) return;
    _extending = true;
    final buffer = _buffer();
    _extend(buffer, start, end, _cellStart(buffer, cell));
  }

  void release() {
    _pressed = _extending = false;
    _forget();
  }

  void _forget() {
    _start?.dispose();
    _end?.dispose();
    _start = _end = null;
  }

  @override
  void dispose() {
    _forget();
    super.dispose();
  }

  @override
  void setSelection(CellAnchor base, CellAnchor extent, {SelectionMode? mode}) {
    if (_extending) {
      base.dispose();
      extent.dispose();
      return;
    }
    final start = _start, end = _end;
    if (!_pressed || !base.attached || !extent.attached) return super.setSelection(base, extent, mode: mode);
    final buffer = _buffer();
    if (start == null || end == null || !start.attached || !end.attached) {
      // A drag opens by selecting just the pressed cell.
      final cell = base.offset;
      if (extent.y == cell.y && extent.x == _cellEnd(buffer, cell).x && extent.x > cell.x) {
        _forget();
        _start = buffer.createAnchorFromOffset(cell);
        _end = buffer.createAnchorFromOffset(extent.offset);
      }
      return super.setSelection(base, extent, mode: mode);
    }
    // xterm2 puts its own start in [base]; [extent] is the end of the pointer's cell going forward, its start going
    // back.
    final pointer = extent.offset.isAfter(base.offset)
        ? _cellStart(buffer, CellOffset(extent.x - 1, extent.y))
        : extent.offset;
    base.dispose();
    extent.dispose();
    _extend(buffer, start, end, pointer, mode: mode);
  }

  void _extend(Buffer buffer, CellAnchor start, CellAnchor end, CellOffset pointer, {SelectionMode? mode}) {
    final origin = start.offset;
    if (pointer.isAfterOrSame(origin)) {
      super.setSelection(
        buffer.createAnchorFromOffset(origin),
        buffer.createAnchorFromOffset(_cellEnd(buffer, pointer)),
        mode: mode,
      );
    } else {
      super.setSelection(buffer.createAnchorFromOffset(end.offset), buffer.createAnchorFromOffset(pointer), mode: mode);
    }
  }

  /// The first column of a wide character when [cell] is its second half, as xterm2 selects.
  static CellOffset _cellStart(Buffer buffer, CellOffset cell) {
    final line = buffer.lines[cell.y];
    if (cell.x > 0 && line.getWidth(cell.x) == 0 && line.getWidth(cell.x - 1) == 2) {
      return CellOffset(cell.x - 1, cell.y);
    }
    return cell;
  }

  static CellOffset _cellEnd(Buffer buffer, CellOffset cell) {
    final start = _cellStart(buffer, cell);
    final width = buffer.lines[start.y].getWidth(start.x) == 2 ? 2 : 1;
    final end = start.x + width;
    return CellOffset(end < buffer.viewWidth ? end : buffer.viewWidth, start.y);
  }
}
