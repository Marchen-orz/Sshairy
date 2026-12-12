import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// A panel to the left of the page it shares a row with, such as the server monitor (docs/UI.md). Its
/// divider resizes it the way the navigation and dock panels resize: a guide while dragging, committed on release;
/// double-click restores the default; arrow keys and semantic increase/decrease step it.
///
/// The page keeps [WorkspaceSize.terminalMin]. A stored [width] that no longer fits is shown smaller and is not
/// rewritten, so it comes back with the window. When the frame itself is narrower than the panel plus
/// [WorkspaceSize.terminalMin], the panel automatically switches to a left overlay instead of squeezing the page.
/// Both [child] and [sidebar] keep their state while the panel hides, shows, resizes or switches between docked and
/// overlay.
class SidebarFrame extends StatefulWidget {
  const SidebarFrame({
    super.key,
    required this.child,
    required this.width,
    required this.onResize,
    required this.resizeLabel,
    this.sidebar,
    this.onClose,
    this.closeLabel,
  });

  final Widget child;

  /// Null while hidden.
  final Widget? sidebar;

  /// Dismisses the sidebar when it is shown as a narrow-window overlay (barrier tap or Escape).
  final VoidCallback? onClose;
  final String? closeLabel;

  /// The stored width, not yet limited by the space there is.
  final double width;

  /// Called with a width that fits the space, only when it differs from what is shown.
  final ValueChanged<double> onResize;
  final String resizeLabel;

  /// The widest the panel gets in [available] width, never below the minimum.
  static double maxWidth(double available) => max(
    WorkspaceSize.monitorMin,
    min(WorkspaceSize.monitorMax, available - WorkspaceSize.divider - WorkspaceSize.terminalMin),
  );

  static double clampWidth(double width, double available) =>
      width.clamp(WorkspaceSize.monitorMin, maxWidth(available)).toDouble();

  @override
  State<SidebarFrame> createState() => _SidebarFrameState();
}

class _SidebarFrameState extends State<SidebarFrame> with SingleTickerProviderStateMixin, PanelPresence {
  final _focus = FocusNode();
  // Keeps the sidebar subtree alive if resizing flips between docked and overlay while it is open.
  final _sidebarKey = GlobalKey();
  // Pointer focus keeps the arrow keys working without leaving the divider highlighted after the drag.
  var _pointerFocus = false;
  double? _guide;
  Widget? _leaving;

  @override
  bool get initiallyOpen => widget.sidebar != null;

  @override
  void didUpdateWidget(SidebarFrame old) {
    super.didUpdateWidget(old);
    // A drag cannot finish on a divider that is gone.
    if (widget.sidebar == null) _guide = null;
    if ((widget.sidebar == null) == (old.sidebar == null)) return;
    if (widget.sidebar == null) _leaving = old.sidebar;
    showPanel(widget.sidebar != null);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scheme = Theme.of(context).colorScheme;
      final available = constraints.maxWidth;
      final fitted = SidebarFrame.clampWidth(widget.width, available);
      final overlay = available < fitted + WorkspaceSize.divider + WorkspaceSize.terminalMin;
      final width = overlay ? min(fitted, max(0.0, available - WorkspaceSize.divider)) : fitted;
      final sidebar = widget.sidebar;
      final visible = sidebar ?? (shown ? _leaving : null);
      final room = overlay ? 0.0 : width + WorkspaceSize.divider;
      const grab = WorkspaceSize.dividerGrab, step = Space.xl;
      double clamp(double w) => SidebarFrame.clampWidth(w, available);
      void resize(double w) {
        final next = clamp(w);
        if (next != width) widget.onResize(next);
      }

      final content = visible == null
          ? null
          : KeyedSubtree(
              key: _sidebarKey,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Material(
                      type: overlay ? MaterialType.canvas : MaterialType.transparency,
                      color: overlay ? scheme.surface : Colors.transparent,
                      child: visible,
                    ),
                  ),
                  const VerticalDivider(width: WorkspaceSize.divider),
                ],
              ),
            );

      return Stack(
        fit: StackFit.expand,
        children: [
          // Always first and positioned, so the page is the same element with or without the panel.
          PanelViewport(progress: panelProgress, extent: room, from: AxisDirection.left, child: widget.child),
          if (content != null && overlay && widget.onClose != null)
            FadeTransition(
              opacity: panelProgress,
              child: ModalBarrier(
                color: Colors.black26,
                dismissible: sidebar != null,
                onDismiss: widget.onClose,
                semanticsLabel: widget.closeLabel,
              ),
            ),
          if (content != null)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: width + WorkspaceSize.divider,
              child: IgnorePointer(
                ignoring: sidebar == null,
                child: PanelSlide(
                  presence: panelProgress,
                  from: AxisDirection.left,
                  child: overlay && widget.onClose != null
                      ? CallbackShortcuts(
                          bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onClose!},
                          child: FocusScope(autofocus: true, child: content),
                        )
                      : content,
                ),
              ),
            ),
          if (sidebar != null && settled)
            Positioned(
              top: 0,
              bottom: 0,
              left: width + WorkspaceSize.divider / 2 - grab / 2,
              width: grab,
              child: Semantics(
                label: widget.resizeLabel,
                value: '${width.round()}',
                increasedValue: '${clamp(width + step).round()}',
                decreasedValue: '${clamp(width - step).round()}',
                onIncrease: () => resize(width + step),
                onDecrease: () => resize(width - step),
                child: MouseRegion(
                  cursor: SystemMouseCursors.resizeColumn,
                  child: Focus(
                    focusNode: _focus,
                    onFocusChange: (focused) => setState(() => _pointerFocus &= focused),
                    onKeyEvent: (_, event) {
                      if (event is! KeyDownEvent) return KeyEventResult.ignored;
                      if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
                        resize(width + step);
                        return KeyEventResult.handled;
                      }
                      if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
                        resize(width - step);
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTapDown: (_) {
                        setState(() => _pointerFocus = true);
                        _focus.requestFocus();
                      },
                      onDoubleTap: () => resize(WorkspaceSize.monitor),
                      onPanStart: (_) {
                        setState(() => _pointerFocus = true);
                        _focus.requestFocus();
                        setState(() => _guide = width);
                      },
                      onPanUpdate: (d) => setState(() => _guide = clamp(_guide! + d.delta.dx)),
                      onPanEnd: (_) {
                        final next = _guide!;
                        setState(() => _guide = null);
                        resize(next);
                      },
                      onPanCancel: () => setState(() => _guide = null),
                      child: _guide != null || (_focus.hasFocus && !_pointerFocus)
                          ? ColoredBox(color: scheme.primary.withValues(alpha: .3))
                          : const SizedBox.expand(),
                    ),
                  ),
                ),
              ),
            ),
          if (sidebar != null && _guide != null)
            Positioned(
              top: 0,
              bottom: 0,
              left: _guide,
              width: 2,
              child: IgnorePointer(child: ColoredBox(color: scheme.primary)),
            ),
        ],
      );
    },
  );
}
