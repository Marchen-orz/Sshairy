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
    final canvas = dark ? p.background : mix(p.background, p.surface, .55);
    return StyleTokens(
      style: style,
      canvas: style.layered ? canvas : p.surface,
      raisedFill: dark ? [mix(p.raised, Colors.white, .045), p.raised] : [p.surface, mix(p.surface, p.background, .5)],
      raisedRing: dark
          ? [Colors.white.withValues(alpha: .10), Colors.white.withValues(alpha: .03)]
          : [mix(p.borderSubtle, p.surface, .45), mix(p.borderSubtle, p.text, .12)],
      sunkenFill: dark ? mix(p.background, Colors.black, .28) : mix(canvas, p.text, .035),
      sunkenRing: dark
          ? [Colors.black.withValues(alpha: .5), Colors.white.withValues(alpha: .07)]
          : [p.text.withValues(alpha: .15), p.surface.withValues(alpha: .9)],
      sunkenShade: Colors.black.withValues(alpha: dark ? .22 : .05),
      shadowNear: dark ? Colors.black.withValues(alpha: .35) : p.text.withValues(alpha: .07),
      shadowFar: dark ? Colors.black.withValues(alpha: .28) : p.text.withValues(alpha: .055),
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

  /// Two soft shadows under a raised surface; [lift] raises the far one (cards 1, hovered 1.8, dialogs ~3).
  List<BoxShadow> shadows([double lift = 1]) => layered
      ? [
          BoxShadow(color: shadowNear, blurRadius: 1.5, offset: const Offset(0, 1)),
          BoxShadow(color: shadowFar, blurRadius: 12 * lift, offset: Offset(0, 4 * lift)),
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
    final top = Color.lerp(color, Colors.white, hovered ? .24 : .16)!;
    return RaisedSurface(
      key: key,
      radius: radius,
      padding: padding,
      width: width,
      height: height,
      alignment: alignment,
      fill: [top, color],
      ring: [Color.lerp(color, Colors.white, .4)!, Color.lerp(color, Colors.black, .28)!],
      shadows: [
        BoxShadow(color: color.withValues(alpha: .32), blurRadius: hovered ? 14 : 12, offset: const Offset(0, 4)),
        BoxShadow(color: Colors.black.withValues(alpha: .12), blurRadius: 1, offset: const Offset(0, 1)),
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
    return Container(
      width: width,
      height: height,
      padding: const EdgeInsets.all(1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: _vertical(ring ?? t.raisedRing),
        boxShadow: shadows ?? t.shadows(lift),
      ),
      child: Container(
        padding: padding,
        alignment: alignment,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius - 1),
          gradient: _vertical(fill ?? t.raisedFill),
        ),
        child: child,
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
