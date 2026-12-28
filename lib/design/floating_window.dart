import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_localizations.dart';
import 'theme.dart';

const _minSize = Size(360, 240);
const _grip = 6.0;

/// One non-modal window inside the app window (docs/UI.md §6). Its content puts a [FloatingWindowBar] on top.
class FloatingWindow extends ChangeNotifier {
  FloatingWindow._(this.id, String label, this._builder, this._size) : label = ValueNotifier(label);

  final Object id;

  /// Shown on the restore strip while minimized.
  final ValueNotifier<String> label;

  /// Asked before the app quits; false keeps it running.
  Future<bool> Function()? confirmClose;

  VoidCallback? _onReveal;

  final Widget Function(BuildContext context, FloatingWindow window) _builder;
  final Size _size;
  late final Widget _content = _WindowScope(
    window: this,
    child: Builder(builder: (context) => _builder(context, this)),
  );
  final _done = Completer<void>();
  _Host? _host;
  Rect? _rect;
  var _maximized = false, _minimized = false;

  bool get maximized => _maximized;
  bool get minimized => _minimized;

  void _changed() => notifyListeners();

  void minimize() => _host?._update(() => _minimized = true);
  void toggleMaximize() {
    _host?._update(() => _maximized = !_maximized);
    notifyListeners();
  }

  /// Restores and raises the window.
  void reveal() {
    _host?._update(() {
      _minimized = false;
      _host!._front(this);
    });
    _onReveal?.call();
  }

  void close() {
    final host = _host;
    if (host == null || !host._windows.remove(this)) return;
    _host = null;
    host._update(() {});
    if (!_done.isCompleted) _done.complete();
  }
}

_Host? _active;

/// Opens a floating window above the page, or raises the one already open with [id]; completes once it closes.
/// Needs a [FloatingWindowHost] in the app.
Future<void> showFloatingWindow(
  BuildContext context, {
  required Object id,
  required String label,
  required Widget Function(BuildContext context, FloatingWindow window) builder,
  Size size = const Size(900, 600),
}) {
  final existing = _find(id);
  if (existing != null) {
    existing.reveal();
    return existing._done.future;
  }
  final host = _active;
  if (host == null) throw StateError('No FloatingWindowHost');
  final window = FloatingWindow._(id, label, builder, size).._host = host;
  host._update(() => host._windows.add(window));
  return window._done.future;
}

/// Restores and raises the open window with [id]; false when there is none.
bool revealFloatingWindow(Object id) {
  final window = _find(id);
  window?.reveal();
  return window != null;
}

/// Asks every window that has something to lose, raising each first; false as soon as one says no.
Future<bool> confirmCloseFloatingWindows() async {
  for (final window in [...?_active?._windows]) {
    final confirm = window.confirmClose;
    if (confirm == null || window._host == null) continue;
    window.reveal();
    if (!await confirm()) return false;
  }
  return true;
}

FloatingWindow? _find(Object id) => _active?._windows.where((w) => w.id == id).firstOrNull;

/// Floating windows above [child] and below any dialog or menu the app opens later.
class FloatingWindowHost extends StatefulWidget {
  const FloatingWindowHost({super.key, required this.child});

  final Widget child;

  @override
  State<FloatingWindowHost> createState() => _Host();
}

class _Host extends State<FloatingWindowHost> {
  final _windows = <FloatingWindow>[];
  var _area = Size.zero;

  @override
  void initState() {
    super.initState();
    _active = this;
  }

  @override
  void dispose() {
    if (_active == this) _active = null;
    for (final window in _windows) {
      window._host = null;
      if (!window._done.isCompleted) window._done.complete();
    }
    _windows.clear();
    super.dispose();
  }

  void _update(VoidCallback change) {
    if (!mounted) return change();
    setState(change);
  }

  void _front(FloatingWindow window) {
    if (_windows.last == window) return;
    _windows
      ..remove(window)
      ..add(window);
  }

  Rect _place(FloatingWindow w) {
    final area = _area;
    if (w._rect == null) {
      final width = math.min(w._size.width, area.width * .9), height = math.min(w._size.height, area.height * .85);
      final cascade = Space.xl * (_windows.indexOf(w) % 5);
      w._rect = Rect.fromLTWH((area.width - width) / 2 + cascade, (area.height - height) / 2 + cascade, width, height);
    }
    final r = w._rect!;
    final width = math.min(r.width, area.width), height = math.min(r.height, area.height);
    final maxLeft = math.max(0.0, area.width - Space.xxl * 2);
    final left = r.left.clamp(math.min(Space.xxl * 2 - width, maxLeft), maxLeft).toDouble();
    final top = r.top.clamp(0.0, math.max(0.0, area.height - WorkspaceSize.titleBarContent)).toDouble();
    return Rect.fromLTWH(left, top, width, height);
  }

  void _move(FloatingWindow w, Offset delta) {
    final r = w._rect;
    if (r != null && !w._maximized) _update(() => w._rect = r.shift(delta));
  }

  /// Leaves maximized under the pointer, keeping the restored size.
  void _unmaximize(FloatingWindow w, double x) {
    if (!w._maximized) return;
    final size = w._rect?.size ?? _minSize;
    _update(() {
      w._maximized = false;
      w._rect = Rect.fromLTWH(
        (x - size.width / 2).clamp(0.0, math.max(0.0, _area.width - size.width)),
        0,
        size.width,
        size.height,
      );
    });
    w._changed();
  }

  void _resize(
    FloatingWindow w,
    Offset d, {
    bool left = false,
    bool top = false,
    bool right = false,
    bool bottom = false,
  }) {
    final r = w._rect;
    if (r == null || w._maximized) return;
    var (l, t, rr, b) = (r.left, r.top, r.right, r.bottom);
    if (left) l = math.min(l + d.dx, rr - _minSize.width);
    if (top) t = (t + d.dy).clamp(0.0, math.max(0.0, b - _minSize.height));
    if (right) rr = math.max(rr + d.dx, l + _minSize.width);
    if (bottom) b = math.max(b + d.dy, t + _minSize.height);
    _update(() => w._rect = Rect.fromLTRB(l, t, rr, b));
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(child: widget.child),
      Positioned.fill(
        child: LayoutBuilder(
          builder: (context, constraints) {
            _area = constraints.biggest;
            final minimized = [
              for (final w in _windows)
                if (w._minimized) w,
            ];
            return Stack(
              children: [
                for (final w in _windows)
                  Positioned.fromRect(
                    key: ObjectKey(w),
                    rect: w._maximized
                        ? Rect.fromLTRB(
                            0,
                            math.min(WorkspaceSize.titleBar, _area.height / 2),
                            _area.width,
                            _area.height,
                          )
                        : _place(w),
                    child: _Frame(host: this, window: w),
                  ),
                if (minimized.isNotEmpty)
                  Positioned(
                    right: Space.lg,
                    bottom: Space.lg,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: Space.sm,
                      children: [for (final w in minimized) _RestoreStrip(window: w)],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    ],
  );
}

class _Frame extends StatelessWidget {
  const _Frame({required this.host, required this.window});

  final _Host host;
  final FloatingWindow window;

  Widget _handle(MouseCursor cursor, void Function(Offset) drag) => MouseRegion(
    cursor: cursor,
    child: GestureDetector(behavior: HitTestBehavior.opaque, onPanUpdate: (d) => drag(d.delta)),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final w = window;
    return Offstage(
      offstage: w._minimized,
      child: ExcludeFocus(
        excluding: w._minimized,
        child: Listener(
          onPointerDown: (_) {
            if (host._windows.last != w) host._update(() => host._front(w));
          },
          child: Entrance(
            duration: Motion.panel,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(Radii.control),
                boxShadow: overlayShadow(theme.brightness),
              ),
              child: Material(
                color: scheme.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(Radii.control),
                  side: BorderSide(color: scheme.outlineVariant),
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    w._content,
                    if (!w._maximized) ...[
                      Positioned(
                        left: 0,
                        top: _grip,
                        bottom: _grip,
                        width: _grip,
                        child: _handle(SystemMouseCursors.resizeLeftRight, (d) => host._resize(w, d, left: true)),
                      ),
                      Positioned(
                        right: 0,
                        top: _grip,
                        bottom: _grip,
                        width: _grip,
                        child: _handle(SystemMouseCursors.resizeLeftRight, (d) => host._resize(w, d, right: true)),
                      ),
                      Positioned(
                        left: _grip,
                        right: _grip,
                        bottom: 0,
                        height: _grip,
                        child: _handle(SystemMouseCursors.resizeUpDown, (d) => host._resize(w, d, bottom: true)),
                      ),
                      Positioned(
                        left: _grip,
                        right: _grip,
                        top: 0,
                        height: _grip / 2,
                        child: _handle(SystemMouseCursors.resizeUpDown, (d) => host._resize(w, d, top: true)),
                      ),
                      for (final (left, top) in const [(true, true), (false, true), (true, false), (false, false)])
                        Positioned(
                          left: left ? 0 : null,
                          right: left ? null : 0,
                          top: top ? 0 : null,
                          bottom: top ? null : 0,
                          width: _grip * 2,
                          height: _grip * 2,
                          child: _handle(
                            left == top
                                ? SystemMouseCursors.resizeUpLeftDownRight
                                : SystemMouseCursors.resizeUpRightDownLeft,
                            (d) => host._resize(w, d, left: left, top: top, right: !left, bottom: !top),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WindowScope extends InheritedNotifier<FloatingWindow> {
  const _WindowScope({required FloatingWindow window, required super.child}) : super(notifier: window);
}

/// The window's top row: drag to move, double-click to maximize; [actions], then minimize, maximize and close.
class FloatingWindowBar extends StatelessWidget {
  const FloatingWindowBar({super.key, required this.title, this.actions = const [], this.onClose});

  final Widget title;
  final List<Widget> actions;

  /// Defaults to closing the window.
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final window = context.dependOnInheritedWidgetOfExactType<_WindowScope>()!.notifier!;
    final host = window._host;
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    Widget button(String tooltip, IconData icon, VoidCallback onPressed) => IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      onPressed: onPressed,
      icon: Icon(icon, size: Space.lg),
    );
    return Material(
      color: scheme.surfaceContainer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (d) => host?._unmaximize(window, d.globalPosition.dx),
        onPanUpdate: (d) => host?._move(window, d.delta),
        child: SizedBox(
          height: WorkspaceSize.titleBarContent,
          child: Row(
            children: [
              const SizedBox(width: Space.md),
              // Only the title takes double clicks, so the buttons answer without waiting out a double tap.
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: window.toggleMaximize,
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: DefaultTextStyle.merge(maxLines: 1, overflow: TextOverflow.ellipsis, child: title),
                  ),
                ),
              ),
              ...actions,
              const SizedBox(width: Space.xs),
              button(l.windowMinimize, AppIcons.remove, window.minimize),
              button(
                window._maximized ? l.windowRestore : l.windowMaximize,
                window._maximized ? AppIcons.filter_none : AppIcons.crop_square,
                window.toggleMaximize,
              ),
              button(l.close, AppIcons.close, onClose ?? window.close),
              const SizedBox(width: Space.xs),
            ],
          ),
        ),
      ),
    );
  }
}

/// Read-only window content that takes the focus while [enabled] and closes with Space, the key that opened it.
class SpaceToClose extends StatefulWidget {
  const SpaceToClose({super.key, required this.window, this.enabled = true, this.onClose, required this.child});

  final FloatingWindow window;
  final bool enabled;

  /// Defaults to closing the window.
  final VoidCallback? onClose;
  final Widget child;

  @override
  State<SpaceToClose> createState() => _SpaceToCloseState();
}

class _SpaceToCloseState extends State<SpaceToClose> {
  static final _arrows = {
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
  };

  final _focus = FocusNode(debugLabel: 'read-only window');

  @override
  void initState() {
    super.initState();
    widget.window._onReveal = _takeFocus;
    _takeFocus();
  }

  @override
  void didUpdateWidget(SpaceToClose old) {
    super.didUpdateWidget(old);
    if (widget.enabled && !old.enabled) _takeFocus();
  }

  @override
  void dispose() {
    widget.window._onReveal = null;
    _focus.dispose();
    super.dispose();
  }

  /// Waits for the frame that lets the window be focused; a dialog above it keeps the focus.
  void _takeFocus() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && widget.enabled && (ModalRoute.of(context)?.isCurrent ?? true)) _focus.requestFocus();
  });

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.enabled) return KeyEventResult.ignored;
    // Leaving with an arrow key would put the next Space on some button.
    if (node.hasPrimaryFocus && _arrows.contains(event.logicalKey)) return KeyEventResult.handled;
    final keys = HardwareKeyboard.instance;
    if (event.logicalKey != LogicalKeyboardKey.space ||
        keys.isControlPressed ||
        keys.isMetaPressed ||
        keys.isAltPressed) {
      return KeyEventResult.ignored;
    }
    // A focused button keeps its Space; selected text does not need it.
    final inText = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null;
    if (!node.hasPrimaryFocus && !inText) return KeyEventResult.ignored;
    // Holding the key that opened the window does not close it again.
    if (event is KeyDownEvent) (widget.onClose ?? widget.window.close)();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) {
      if (widget.enabled && !_focus.hasFocus) _focus.requestFocus();
    },
    child: Focus(
      focusNode: _focus,
      canRequestFocus: widget.enabled,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: widget.child,
    ),
  );
}

class _RestoreStrip extends StatelessWidget {
  const _RestoreStrip({required this.window});

  final FloatingWindow window;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(Radii.control),
        boxShadow: overlayShadow(theme.brightness),
      ),
      child: Material(
        color: scheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: window.reveal,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.description_outlined, size: Space.lg, color: scheme.onSurfaceVariant),
                const SizedBox(width: Space.sm),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 200),
                  child: ValueListenableBuilder(
                    valueListenable: window.label,
                    builder: (context, label, _) => Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
