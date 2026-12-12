import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'brand_palette.dart';

part 'app_icons.dart';

/// Interface styles, orthogonal to [Accent] and brightness (docs/UI.md §2). Persisted by name; to add one,
/// add a value here and give it tokens in [StyleTokens.build].
enum InterfaceStyle {
  clear,
  cumulus;

  /// Raised cards and buttons, sunken fields (micro-3D).
  bool get layered => this == cumulus;

  /// Lucide glyphs in place of Material ones where [AppIcons] maps them.
  bool get lucideIcons => this == cumulus;
}

/// Marks every element dirty once, so subtrees that do not depend on the theme pick up swapped icon glyphs.
/// State is kept; only builds run again.
void rebuildAllElements() {
  void visit(Element e) {
    e.markNeedsBuild();
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
}

/// Surface layers for the current style: raised (cards, buttons), flat, sunken (fields, tracks).
class StyleTokens extends ThemeExtension<StyleTokens> {
  const StyleTokens({
    required this.style,
    required this.canvas,
    required this.raisedFill,
    required this.raisedRing,
    required this.sunkenFill,
    required this.sunkenRing,
    required this.sunkenShade,
    required this.shadowNear,
    required this.shadowFar,
    required this.flatFill,
    required this.flatBorder,
  });

  factory StyleTokens.build(InterfaceStyle style, BrandPalette p) {
    final dark = p.brightness == Brightness.dark;
    Color mix(Color a, Color b, double t) => Color.lerp(a, b, t)!;
    // The palette's own page tint behind white cards; dark pages sit a step below the raised surfaces.
    final canvas = dark ? mix(p.background, Colors.black, .22) : p.background;
    return StyleTokens(
      style: style,
      canvas: style.layered ? canvas : p.surface,
      // Solid surfaces with neutral edges, lighter on top and heavier below, like light from above.
      raisedFill: dark ? [mix(p.raised, Colors.white, .03), p.raised] : [p.surface, p.surface],
      raisedRing: dark
          ? [Colors.white.withValues(alpha: .12), Colors.white.withValues(alpha: .05)]
          : [Colors.black.withValues(alpha: .07), Colors.black.withValues(alpha: .14)],
      // Light fields are white wells on the tinted page; dark ones go below the page.
      sunkenFill: dark ? mix(p.background, Colors.black, .4) : p.surface,
      sunkenRing: dark
          ? [Colors.black.withValues(alpha: .5), Colors.white.withValues(alpha: .08)]
          : [Colors.black.withValues(alpha: .18), Colors.black.withValues(alpha: .1)],
      sunkenShade: Colors.black.withValues(alpha: dark ? .28 : .05),
      shadowNear: Colors.black.withValues(alpha: dark ? .5 : .08),
      shadowFar: Colors.black.withValues(alpha: dark ? .4 : .08),
      flatFill: p.surface,
      flatBorder: p.borderSubtle,
    );
  }

  static StyleTokens of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<StyleTokens>() ?? StyleTokens.build(InterfaceStyle.clear, BrandPalette.fromTheme(theme));
  }

  final InterfaceStyle style;

  /// The page behind raised cards; a touch deeper than the cards in layered styles.
  final Color canvas;
  final List<Color> raisedFill, raisedRing, sunkenRing;
  final Color sunkenFill, sunkenShade, shadowNear, shadowFar;

  /// What raised and sunken surfaces fall back to in flat styles.
  final Color flatFill, flatBorder;

  bool get layered => style.layered;

  /// The page colour: [canvas] in layered styles, [flat] otherwise.
  Color canvasOr(Color flat) => layered ? canvas : flat;

  /// Two soft shadows under a raised surface; [lift] raises the far one (cards 1, hovered 1.8, dialogs ~3).
  List<BoxShadow> shadows([double lift = 1]) => layered
      ? [
          BoxShadow(color: shadowNear, blurRadius: 2, offset: const Offset(0, 1)),
          BoxShadow(color: shadowFar, blurRadius: 14 * lift, offset: Offset(0, 5 * lift), spreadRadius: -3),
        ]
      : const [];

  @override
  StyleTokens copyWith() => this;

  @override
  StyleTokens lerp(StyleTokens? other, double t) => t < .5 || other == null ? this : other;
}

LinearGradient _vertical(List<Color> colors) =>
    LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: colors);

/// A raised surface: bevel ring, soft vertical fill and two shadows. Flat styles draw a plain bordered surface.
class RaisedSurface extends StatelessWidget {
  const RaisedSurface({
    super.key,
    this.child,
    this.radius = 12,
    this.padding,
    this.width,
    this.height,
    this.alignment,
    this.lift = 1,
    this.fill,
    this.ring,
    this.shadows,
  });

  /// A filled accent surface, e.g. the primary button body.
  factory RaisedSurface.accent(
    Color color, {
    Key? key,
    Widget? child,
    double radius = 8,
    EdgeInsetsGeometry? padding,
    double? width,
    double? height,
    AlignmentGeometry? alignment,
    bool hovered = false,
  }) {
    final body = hovered ? Color.lerp(color, Colors.white, .06)! : color;
    return RaisedSurface(
      key: key,
      radius: radius,
      padding: padding,
      width: width,
      height: height,
      alignment: alignment,
      fill: [body, body],
      ring: [Color.lerp(body, Colors.white, .18)!, Color.lerp(body, Colors.black, .18)!],
      // Neutral shadows only; a coloured glow smears under the button.
      shadows: [
        BoxShadow(color: Colors.black.withValues(alpha: .16), blurRadius: 2, offset: const Offset(0, 1)),
        BoxShadow(
          color: Colors.black.withValues(alpha: hovered ? .12 : .08),
          blurRadius: hovered ? 10 : 6,
          offset: const Offset(0, 3),
          spreadRadius: -2,
        ),
      ],
      child: child,
    );
  }

  final Widget? child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final double? width, height;
  final AlignmentGeometry? alignment;
  final double lift;
  final List<Color>? fill, ring;
  final List<BoxShadow>? shadows;

  @override
  Widget build(BuildContext context) {
    final t = StyleTokens.of(context);
    if (!t.layered && fill == null) {
      return Container(
        width: width,
        height: height,
        padding: padding,
        alignment: alignment,
        decoration: BoxDecoration(
          color: t.flatFill,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: t.flatBorder),
        ),
        child: child,
      );
    }
    // The edge is a 1 px stroke over the fill, so a translucent fill never tints itself with the edge colour.
    return CustomPaint(
      foregroundPainter: _Ring(ring ?? t.raisedRing, radius),
      child: Container(
        width: width,
        height: height,
        padding: const EdgeInsets.all(1),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          gradient: _vertical(fill ?? t.raisedFill),
          boxShadow: shadows ?? t.shadows(lift),
        ),
        child: Container(padding: padding, alignment: alignment, child: child),
      ),
    );
  }
}

class _Ring extends CustomPainter {
  const _Ring(this.colors, this.radius);

  final List<Color> colors;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(.5);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius - .5)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..shader = _vertical(colors).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_Ring old) => old.radius != radius || !listEquals(old.colors, colors);
}

/// Paint behind the ink without taking a pixel from the row's content or hit area.
/// Dense lists use bevels only, never a blurred shadow per item.
class ListRowSurface extends StatefulWidget {
  const ListRowSurface({
    super.key,
    required this.child,
    this.selected = false,
    this.enabled = true,
    this.flatSelection,
    this.inset = EdgeInsets.zero,
    this.borderRadius,
    this.clipBehavior = Clip.none,
  });

  ListRowSurface.tile(ListTile tile, {Key? key})
    : this(key: key, selected: tile.selected, enabled: tile.enabled && tile.onTap != null, child: tile);

  final Widget child;
  final bool selected, enabled;
  final Color? flatSelection;
  final EdgeInsets inset;
  final BorderRadius? borderRadius;
  final Clip clipBehavior;

  @override
  State<ListRowSurface> createState() => _ListRowSurfaceState();
}

class _ListRowSurfaceState extends State<ListRowSurface> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = StyleTokens.of(context);
    final primary = Theme.of(context).colorScheme.primary;
    if (!tokens.layered) {
      if (widget.child is ListTile) return widget.child;
      return Material(
        color: widget.selected ? widget.flatSelection ?? primary.withValues(alpha: .14) : Colors.transparent,
        borderRadius: widget.borderRadius,
        clipBehavior: widget.clipBehavior,
        child: widget.child,
      );
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    final hover = widget.enabled && _hovered;
    final selected = widget.selected;
    final radius = widget.borderRadius?.topLeft.x ?? 7;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          if (selected || hover)
            Positioned.fill(
              left: widget.inset.left,
              right: widget.inset.right,
              top: widget.inset.top,
              bottom: widget.inset.bottom,
              child: RaisedSurface(
                radius: radius,
                // Flat tints, no shadow: a light accent wash with a crisp accent edge; neutral on hover.
                shadows: const [],
                fill: selected
                    ? List.filled(2, primary.withValues(alpha: (dark ? .18 : .09) + (hover ? .03 : 0)))
                    : List.filled(2, Theme.of(context).colorScheme.onSurface.withValues(alpha: dark ? .07 : .045)),
                ring: List.filled(2, selected ? primary.withValues(alpha: dark ? .55 : .45) : Colors.transparent),
              ),
            ),
          Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(radius),
            clipBehavior: widget.clipBehavior,
            child: widget.child,
          ),
        ],
      ),
    );
  }
}

/// A sunken well with an inner top shade: fields, segmented tracks, progress tracks.
class SunkenSurface extends StatelessWidget {
  const SunkenSurface({super.key, this.child, this.radius = 8, this.padding, this.width, this.height, this.fill});

  final Widget? child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final double? width, height;
  final Color? fill;

  @override
  Widget build(BuildContext context) {
    final t = StyleTokens.of(context);
    if (!t.layered) {
      return Container(
        width: width,
        height: height,
        padding: padding,
        decoration: BoxDecoration(
          color: fill ?? t.flatFill,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: t.flatBorder),
        ),
        child: child,
      );
    }
    final shadeStop = height == null ? .2 : (5 / height!).clamp(.05, .5);
    return Container(
      width: width,
      height: height,
      padding: const EdgeInsets.all(1),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(radius), gradient: _vertical(t.sunkenRing)),
      child: Container(
        padding: padding,
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(radius - 1), color: fill ?? t.sunkenFill),
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius - 1),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0, shadeStop],
            colors: [t.sunkenShade, t.sunkenShade.withValues(alpha: 0)],
          ),
        ),
        child: child,
      ),
    );
  }
}
