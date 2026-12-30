import 'dart:math';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// Which side of its anchor a popup opens on; it flips when there is no room.
enum PopupPlacement { below, right }

/// The global rectangle [context]'s widget occupies, for anchoring a popup to it.
Rect anchorOf(BuildContext context) {
  final box = context.findRenderObject()! as RenderBox;
  return MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
}

/// A zero-size anchor at a pointer position, for context menus.
Rect anchorAt(Offset position) => Rect.fromLTWH(position.dx, position.dy, 0, 0);

/// Opens [builder] next to [anchor]. Esc, a click outside or popping closes it, and focus returns to where it was.
Future<T?> showAnchoredPopup<T>({
  required BuildContext context,
  required Rect anchor,
  required WidgetBuilder builder,
  PopupPlacement placement = PopupPlacement.below,
  double? width,
  double maxHeight = 440,
  double gap = 4,
}) {
  final navigator = Navigator.of(context);
  final viewport = navigator.context.findRenderObject()! as RenderBox;
  final local = Rect.fromPoints(viewport.globalToLocal(anchor.topLeft), viewport.globalToLocal(anchor.bottomRight));
  return navigator.push(
    _AnchoredRoute<T>(
      anchor: local,
      builder: builder,
      placement: placement,
      width: width,
      maxHeight: maxHeight,
      gap: gap,
      duration: Motion.overlay(context, Motion.normal),
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      capturedThemes: InheritedTheme.capture(from: context, to: navigator.context),
    ),
  );
}

class _AnchoredRoute<T> extends PopupRoute<T> {
  _AnchoredRoute({
    required this.anchor,
    required this.builder,
    required this.placement,
    required this.width,
    required this.maxHeight,
    required this.gap,
    required this.duration,
    required this.barrierLabel,
    required this.capturedThemes,
  });

  final Rect anchor;
  final WidgetBuilder builder;
  final PopupPlacement placement;
  final double? width;
  final double maxHeight, gap;
  final Duration duration;
  final CapturedThemes capturedThemes;

  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration => duration;

  @override
  Duration get reverseTransitionDuration => duration == Duration.zero ? Duration.zero : Motion.quick;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      LayoutBuilder(
        builder: (context, box) {
          final layout = _AnchorLayout(anchor, placement, width, maxHeight, gap);
          return CustomSingleChildLayout(
            delegate: layout,
            child: popupTransition(
              context,
              animation,
              // Lists inside would otherwise pad themselves again for the phone's status and navigation bars.
              MediaQuery.removePadding(
                context: context,
                removeTop: true,
                removeBottom: true,
                removeLeft: true,
                removeRight: true,
                child: capturedThemes.wrap(Builder(builder: builder)),
              ),
              offset: placement == PopupPlacement.below ? const Offset(0, -6) : const Offset(-6, 0),
              duration: Motion.normal,
            ),
          );
        },
      );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

class _AnchorLayout extends SingleChildLayoutDelegate {
  const _AnchorLayout(this.anchor, this.placement, this.width, this.maxHeight, this.gap);

  static const _margin = 8.0;

  final Rect anchor;
  final PopupPlacement placement;
  final double? width;
  final double maxHeight, gap;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = max(0.0, constraints.maxWidth - 2 * _margin);
    final maxH = min(maxHeight, max(0.0, constraints.maxHeight - 2 * _margin));
    final w = width == null ? null : min(width!, maxW);
    return BoxConstraints(minWidth: w ?? 0, maxWidth: w ?? maxW, maxHeight: maxH);
  }

  @override
  Offset getPositionForChild(Size size, Size child) {
    double clampX(double x) => x.clamp(_margin, max(_margin, size.width - child.width - _margin)).toDouble();
    double clampY(double y) => y.clamp(_margin, max(_margin, size.height - child.height - _margin)).toDouble();
    if (placement == PopupPlacement.right) {
      var x = anchor.right + gap;
      if (x + child.width > size.width - _margin) x = anchor.left - gap - child.width;
      return Offset(clampX(x), clampY(anchor.top));
    }
    var y = anchor.bottom + gap;
    if (y + child.height > size.height - _margin && anchor.top - gap - child.height >= _margin) {
      y = anchor.top - gap - child.height;
    }
    return Offset(clampX(anchor.left), clampY(y));
  }

  @override
  bool shouldRelayout(_AnchorLayout old) =>
      anchor != old.anchor ||
      placement != old.placement ||
      width != old.width ||
      maxHeight != old.maxHeight ||
      gap != old.gap;
}

/// The rounded, bordered, shadowed card every popup draws on.
class PopupSurface extends StatelessWidget {
  const PopupSurface({
    super.key,
    required this.child,
    this.radius = Radii.card,
    this.padding = EdgeInsets.zero,
    this.opacity = 1,
    this.frosted = true,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final double opacity;
  final bool frosted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final glassRadius = tokens.glassRadius(radius);

    final surface = tokens.glass
        ? DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(glassRadius),
              boxShadow: tokens.lightGlass ? null : overlayShadow(theme.brightness),
            ),
            child: CustomPaint(
              foregroundPainter: GlassRimPainter(
                light: tokens.lightGlass,
                outerShadows: tokens.lightGlass ? tokens.shadows(2) : const [],
                ring: tokens.raisedRing,
                radius: glassRadius,
                meniscus: tokens.glassMeniscus,
                hairline: tokens.glassHairline,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(glassRadius),
                child: BackdropFilter(
                  enabled: frosted,
                  filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(glassRadius),
                      color: frosted ? tokens.popupFill.first : Color.alphaBlend(tokens.popupFill.first, tokens.canvas),
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      borderRadius: BorderRadius.circular(glassRadius),
                      clipBehavior: Clip.antiAlias,
                      child: Padding(padding: padding, child: child),
                    ),
                  ),
                ),
              ),
            ),
          )
        : tokens.layered
        ? DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: tokens.raisedRing,
              ),
              boxShadow: overlayShadow(theme.brightness),
            ),
            child: Padding(
              padding: const EdgeInsets.all(1),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius - 1),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: tokens.raisedFill,
                  ),
                ),
                child: Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(radius - 1),
                  clipBehavior: Clip.antiAlias,
                  child: Padding(padding: padding, child: child),
                ),
              ),
            ),
          )
        : DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              boxShadow: overlayShadow(theme.brightness),
            ),
            child: Material(
              color: scheme.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(radius),
                side: BorderSide(color: scheme.outlineVariant),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(padding: padding, child: child),
            ),
          );
    return opacity < 1 ? Opacity(opacity: opacity, child: surface) : surface;
  }
}

/// Up and down move between the focusable rows of a popup list.
class PopupKeys extends StatelessWidget {
  const PopupKeys({super.key, required this.child, this.autofocus = false});

  final Widget child;

  /// Holds initial focus on the popup itself so arrow keys navigate without pre-highlighting the first row.
  final bool autofocus;

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.arrowDown): NextFocusIntent(),
      SingleActivator(LogicalKeyboardKey.arrowUp): PreviousFocusIntent(),
    },
    child: FocusTraversalGroup(
      child: autofocus ? Focus(autofocus: true, skipTraversal: true, child: child) : child,
    ),
  );
}

/// One row of a menu or option list: hover and focus tint, keyboard activation, a rounded highlight.
class PopupRow extends StatelessWidget {
  const PopupRow({
    super.key,
    required this.child,
    required this.onTap,
    this.selected = false,
    this.autofocus = false,
    this.height = 32,
  });

  final Widget child;
  final VoidCallback? onTap;
  final bool selected, autofocus;
  final double height;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final layered = StyleTokens.of(context).layered;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.xs),
      child: ListRowSurface(
        selected: selected,
        enabled: onTap != null,
        flatSelection: scheme.primary.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(6),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          autofocus: autofocus,
          onTap: onTap,
          hoverColor: layered ? Colors.transparent : scheme.onSurface.withValues(alpha: .06),
          focusColor: scheme.primary.withValues(alpha: .14),
          highlightColor: scheme.onSurface.withValues(alpha: .08),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: height),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Align(alignment: AlignmentDirectional.centerStart, widthFactor: 1, child: child),
            ),
          ),
        ),
      ),
    );
  }
}
