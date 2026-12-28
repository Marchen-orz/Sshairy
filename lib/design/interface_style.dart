import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'brand_palette.dart';

part 'app_icons.dart';

/// Interface styles, orthogonal to [Accent] and brightness (docs/UI.md §2). Persisted by name; to add one,
/// add a value here and give it tokens in [StyleTokens.build].
enum InterfaceStyle {
  clear,
  cumulus,
  dew;

  /// Raised cards and buttons, sunken fields.
  bool get layered => this != clear;

  /// Liquid Glass ("Dew"): clear translucent glass, curved inner meniscus, dual-corner Fresnel specular rim,
  /// capsule/squircle geometry and real frosted BackdropFilter overlays.
  bool get glass => this == dew;

  /// Lucide glyphs in place of Material ones where [AppIcons] maps them.
  bool get lucideIcons => this != clear;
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
    required this.raisedEdge,
    required this.popupFill,
    required this.glassMeniscus,
    required this.glassHairline,
    this.lightGlass = false,
    required this.sunkenFill,
    required this.sunkenRing,
    required this.sunkenShade,
    required this.fieldBorder,
    required this.shadowNear,
    required this.shadowFar,
    required this.flatFill,
    required this.flatBorder,
  });

  factory StyleTokens.build(InterfaceStyle style, BrandPalette p) {
    final dark = p.brightness == Brightness.dark;
    Color mix(Color a, Color b, double t) => Color.lerp(a, b, t)!;
    if (style == InterfaceStyle.dew) {
      // Keep the user's BrandPalette strictly untouched: only pure white/black alpha and p.surface / p.borderSubtle.
      final glassCard = dark
          ? Color.alphaBlend(Colors.white.withValues(alpha: .07), p.surface).withValues(alpha: .54)
          : p.surface.withValues(alpha: .62);
      final glassPopup = dark
          ? Color.alphaBlend(Colors.white.withValues(alpha: .08), p.surface).withValues(alpha: .58)
          : p.surface.withValues(alpha: .68);
      final rimHi = Colors.white.withValues(alpha: dark ? .52 : 1.0);
      final rimMid = Colors.white.withValues(alpha: dark ? .32 : .94);
      final rimLo = dark ? Colors.white.withValues(alpha: .05) : p.borderSubtle.withValues(alpha: .8);
      return StyleTokens(
        style: style,
        canvas: p.background,
        raisedFill: [glassCard, glassCard],
        // Dark sweep stops: [0° right, 45° bottom-right peak, 135° bottom-left valley, 225° top-left peak, 315° top-right valley].
        raisedRing: [rimLo, rimMid, rimLo, rimHi, rimLo],
        raisedEdge: dark ? Colors.white.withValues(alpha: .16) : p.borderSubtle.withValues(alpha: .62),
        popupFill: [glassPopup, glassPopup],
        glassMeniscus: dark ? Colors.white.withValues(alpha: .13) : p.borderSubtle.withValues(alpha: .85),
        lightGlass: !dark,
        glassHairline: dark ? Colors.white.withValues(alpha: .06) : p.borderSubtle.withValues(alpha: .58),
        sunkenFill: dark ? Colors.white.withValues(alpha: .055) : p.surface.withValues(alpha: .68),
        sunkenRing: dark
            ? [Colors.white.withValues(alpha: .06), Colors.white.withValues(alpha: .16)]
            : [p.borderSubtle.withValues(alpha: .72), Colors.white.withValues(alpha: .98)],
        sunkenShade: Colors.black.withValues(alpha: dark ? .14 : .03),
        fieldBorder: dark ? Colors.white.withValues(alpha: .15) : p.borderSubtle.withValues(alpha: .72),
        shadowNear: Colors.black.withValues(alpha: dark ? .28 : .065),
        shadowFar: Colors.black.withValues(alpha: dark ? .36 : .08),
        flatFill: p.surface,
        flatBorder: p.borderSubtle,
      );
    }
    // The palette's own page tint behind white cards; dark pages sit a step below the raised surfaces.
    final canvas = dark ? mix(p.background, Colors.black, .22) : p.background;
    final raisedRing = dark
        ? [Colors.white.withValues(alpha: .12), Colors.white.withValues(alpha: .05)]
        : [Colors.black.withValues(alpha: .07), Colors.black.withValues(alpha: .14)];
    final sunkenRing = dark
        ? [Colors.black.withValues(alpha: .5), Colors.white.withValues(alpha: .08)]
        : [Colors.black.withValues(alpha: .18), Colors.black.withValues(alpha: .1)];
    final raisedFill = dark ? [mix(p.raised, Colors.white, .03), p.raised] : [p.surface, p.surface];
    return StyleTokens(
      style: style,
      canvas: style.layered ? canvas : p.surface,
      // Solid surfaces with neutral edges, lighter on top and heavier below, like light from above.
      raisedFill: raisedFill,
      raisedRing: raisedRing,
      raisedEdge: raisedRing.last,
      popupFill: raisedFill,
      glassMeniscus: Colors.transparent,
      glassHairline: Colors.transparent,
      // Light fields are white wells on the tinted page; dark ones go below the page.
      sunkenFill: dark ? mix(p.background, Colors.black, .4) : p.surface,
      sunkenRing: sunkenRing,
      sunkenShade: Colors.black.withValues(alpha: dark ? .28 : .05),
      fieldBorder: sunkenRing.first,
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
  final List<Color> raisedFill, raisedRing, popupFill, sunkenRing;
  final bool lightGlass;
  final Color raisedEdge, glassMeniscus, glassHairline;
  final Color sunkenFill, sunkenShade, fieldBorder, shadowNear, shadowFar;

  /// What raised and sunken surfaces fall back to in flat styles.
  final Color flatFill, flatBorder;

  bool get layered => style.layered;
  bool get glass => style.glass;

  /// The page colour: [canvas] in layered styles, [flat] otherwise.
  Color canvasOr(Color flat) => layered ? canvas : flat;

  /// Liquid Glass adopts softer concentric squircles for cards/panels and capsules for controls.
  double glassRadius(double radius) {
    if (!glass || radius >= 99) return radius;
    if (radius <= 5) return radius + 1;
    if (radius <= 8.5) return 999;
    if (radius <= 12.5) return 18;
    if (radius <= 14.5) return 22;
    return radius;
  }

  /// Two soft shadows under a raised surface; [lift] raises the far one (cards 1, hovered 1.8, dialogs ~3).
  List<BoxShadow> shadows([double lift = 1]) {
    if (!layered) return const [];
    if (glass) {
      return [
        BoxShadow(color: shadowNear, blurRadius: 3, offset: const Offset(0, 1)),
        BoxShadow(color: shadowFar, blurRadius: 22 * lift, offset: Offset(0, 8 * lift), spreadRadius: -5),
      ];
    }
    return [
      BoxShadow(color: shadowNear, blurRadius: 2, offset: const Offset(0, 1)),
      BoxShadow(color: shadowFar, blurRadius: 14 * lift, offset: Offset(0, 5 * lift), spreadRadius: -3),
    ];
  }

  @override
  StyleTokens copyWith() => this;

  @override
  StyleTokens lerp(StyleTokens? other, double t) => t < .5 || other == null ? this : other;
}

LinearGradient _vertical(List<Color> colors) =>
    LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: colors);

/// Optical Liquid Glass rim: a clear center, a soft curved inner meniscus glow along the perimeter,
/// a crisp dual-corner Fresnel specular highlight (top-left & bottom-right), and an outer micro-hairline.
class GlassRimPainter extends CustomPainter {
  const GlassRimPainter({
    required this.ring,
    required this.radius,
    required this.meniscus,
    this.hairline = Colors.transparent,
    this.sweep = true,
    this.light = false,
    this.outerShadows = const [],
  });

  final List<Color> ring;
  final double radius;
  final Color meniscus, hairline;
  final bool sweep, light;
  final List<BoxShadow> outerShadows;

  static const _sweepStops = [0.0, 0.13, 0.37, 0.63, 0.88];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    final maxR = math.min(size.width, size.height) / 2;
    final r = math.min(radius, maxR);
    final bounds = Offset.zero & size;
    final clipRRect = RRect.fromRectAndRadius(bounds, Radius.circular(r));

    // Fade concentric strokes smoothly away from the rim without a backdrop-sized clip or blurred masks.
    final edge = Paint()..style = PaintingStyle.stroke;
    for (final shadow in outerShadows) {
      const steps = 6;
      for (var i = 1; i <= steps; i++) {
        final fraction = i / steps;
        final falloff = 1 - fraction;
        final width = shadow.blurRadius * fraction * .55;
        edge
          ..strokeWidth = width
          ..color = shadow.color.withValues(alpha: shadow.color.a * falloff * falloff * .09);
        final shifted = shadow.offset == Offset.zero ? clipRRect : clipRRect.shift(shadow.offset * (fraction * .35));
        canvas.drawRRect(shifted.inflate(width / 2), edge);
      }
    }
    if (meniscus.a > 0 && maxR > 3) {
      final depth = math.min(maxR, 9.0);
      for (var i = 1; i <= 5; i++) {
        final width = depth * i / 5;
        edge
          ..strokeWidth = width
          ..color = meniscus.withValues(alpha: meniscus.a * (6 - i) * .036);
        canvas.drawRRect(clipRRect.deflate(width / 2), edge);
      }
    }

    // 2. Subtle outer containment hairline so clear glass stays crisp on pale canvases.
    if (hairline.a > 0) {
      final outer = bounds.deflate(.35);
      canvas.drawRRect(
        RRect.fromRectAndRadius(outer, Radius.circular(math.max(0, r - .35))),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = .9
          ..color = hairline,
      );
    }

    // 3. Dual-corner Fresnel specular rim (peaking at top-left & bottom-right curves).
    if (ring.isNotEmpty && ring.any((c) => c.a > 0)) {
      final rimRect = bounds.deflate(1.0);
      final rimRRect = RRect.fromRectAndRadius(rimRect, Radius.circular(math.max(0, r - 1.0)));
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = light && sweep ? 1.65 : 1.35;
      if (ring.every((color) => color == ring.first)) {
        paint.color = ring.first;
      } else if (sweep && ring.length == 5) {
        // Aim at the midpoint of each corner arc, even on long capsules.
        final inset = r * (1 - math.sqrt1_2);
        final peak = light ? math.atan2(size.height / 2 - inset, size.width / 2 - inset) / (2 * math.pi) : 0.0;
        paint.shader = SweepGradient(
          colors: [...ring, ring.first],
          stops: light ? [0, peak, .5 - peak, .5 + peak, 1 - peak, 1] : const [..._sweepStops, 1.0],
        ).createShader(rimRect);
      } else {
        paint.shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: ring,
        ).createShader(rimRect);
      }
      canvas.drawRRect(rimRRect, paint);
    }
  }

  @override
  bool shouldRepaint(GlassRimPainter old) =>
      old.radius != radius ||
      old.meniscus != meniscus ||
      old.hairline != hairline ||
      !listEquals(old.outerShadows, outerShadows) ||
      old.light != light ||
      old.sweep != sweep ||
      !listEquals(old.ring, ring);
}

/// A raised surface: bevel ring, soft vertical fill and two shadows (or translucent Liquid Glass with Fresnel rim).
/// Flat styles draw a plain bordered surface.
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
  }) : _accent = null,
       _hovered = false;

  const RaisedSurface._accent(
    Color this._accent,
    this._hovered, {
    super.key,
    this.child,
    this.radius = 8,
    this.padding,
    this.width,
    this.height,
    this.alignment,
  }) : lift = 1,
       fill = null,
       ring = null,
       shadows = null;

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
  }) => RaisedSurface._accent(
    color,
    hovered,
    key: key,
    radius: radius,
    padding: padding,
    width: width,
    height: height,
    alignment: alignment,
    child: child,
  );

  final Widget? child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final double? width, height;
  final AlignmentGeometry? alignment;
  final double lift;
  final List<Color>? fill, ring;
  final List<BoxShadow>? shadows;
  final Color? _accent;
  final bool _hovered;

  @override
  Widget build(BuildContext context) {
    final t = StyleTokens.of(context);
    if (!t.layered && fill == null && _accent == null) {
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
    if (_accent != null) {
      final color = _accent;
      final body = _hovered ? Color.lerp(color, Colors.white, t.glass ? .08 : .06)! : color;
      if (t.glass) {
        final r = t.glassRadius(radius);
        final hi = Colors.white.withValues(alpha: _hovered ? .86 : .76);
        final mid = Colors.white.withValues(alpha: .46);
        final lo = Colors.white.withValues(alpha: .12);
        return CustomPaint(
          foregroundPainter: GlassRimPainter(
            ring: [lo, mid, lo, hi, lo],
            light: t.lightGlass,
            radius: r,
            meniscus: Colors.white.withValues(alpha: _hovered ? .36 : .28),
          ),
          child: Container(
            width: width,
            height: height,
            padding: const EdgeInsets.all(1),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(r),
              // Uniform luminous tinted glass — no metallic gradient.
              color: body.withValues(alpha: .88),
              boxShadow: [
                BoxShadow(color: Colors.black.withValues(alpha: .12), blurRadius: 3, offset: const Offset(0, 1)),
                BoxShadow(
                  color: Colors.black.withValues(alpha: _hovered ? .16 : .1),
                  blurRadius: _hovered ? 16 : 12,
                  offset: const Offset(0, 5),
                  spreadRadius: -3,
                ),
              ],
            ),
            child: Container(padding: padding, alignment: alignment, child: child),
          ),
        );
      }
      return CustomPaint(
        foregroundPainter: _Ring([Color.lerp(body, Colors.white, .18)!, Color.lerp(body, Colors.black, .18)!], radius),
        child: Container(
          width: width,
          height: height,
          padding: const EdgeInsets.all(1),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            gradient: _vertical([body, body]),
            // Neutral shadows only; a coloured glow smears under the button.
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: .16), blurRadius: 2, offset: const Offset(0, 1)),
              BoxShadow(
                color: Colors.black.withValues(alpha: _hovered ? .12 : .08),
                blurRadius: _hovered ? 10 : 6,
                offset: const Offset(0, 3),
                spreadRadius: -2,
              ),
            ],
          ),
          child: Container(padding: padding, alignment: alignment, child: child),
        ),
      );
    }
    final activeFill = fill ?? t.raisedFill;
    final activeRing = ring ?? t.raisedRing;
    final solid = activeFill.every((color) => color == activeFill.first);
    if (t.glass) {
      final r = t.glassRadius(radius);
      final clearFill = activeFill.every((c) => c.a == 0);
      final customRing = ring != null;
      final outerShadow = t.lightGlass && shadows == null && !clearFill;
      return CustomPaint(
        foregroundPainter: clearFill && activeRing.every((c) => c.a == 0)
            ? null
            : GlassRimPainter(
                ring: activeRing,
                radius: r,
                meniscus: clearFill ? Colors.transparent : t.glassMeniscus,
                hairline: clearFill || customRing ? Colors.transparent : t.glassHairline,
                outerShadows: outerShadow ? t.shadows(lift) : const [],
                sweep: !customRing,
                light: t.lightGlass,
              ),
        child: Container(
          width: width,
          height: height,
          padding: const EdgeInsets.all(1),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(r),
            color: solid ? activeFill.first : null,
            gradient: solid ? null : _vertical(activeFill),
            boxShadow: outerShadow ? null : shadows ?? t.shadows(lift),
          ),
          child: Container(padding: padding, alignment: alignment, child: child),
        ),
      );
    }
    // The edge is a 1 px stroke over the fill, so a translucent fill never tints itself with the edge colour.
    return CustomPaint(
      foregroundPainter: _Ring(activeRing, radius),
      child: Container(
        width: width,
        height: height,
        padding: const EdgeInsets.all(1),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          color: solid ? activeFill.first : null,
          gradient: solid ? null : _vertical(activeFill),
          boxShadow: shadows ?? t.shadows(lift),
        ),
        child: Container(padding: padding, alignment: alignment, child: child),
      ),
    );
  }
}

void _paintRing(Canvas canvas, Rect rect, double radius, List<Color> colors, {double strokeWidth = 1}) {
  if (rect.isEmpty || colors.isEmpty) return;
  final inset = rect.deflate(strokeWidth / 2);
  if (inset.isEmpty) return;
  final maxR = math.min(rect.width, rect.height) / 2;
  final paint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = strokeWidth;
  if (colors.every((color) => color == colors.first)) {
    paint.color = colors.first;
  } else {
    paint.shader = _vertical(colors).createShader(inset);
  }
  canvas.drawRRect(
    RRect.fromRectAndRadius(inset, Radius.circular(math.max(0, math.min(radius, maxR) - strokeWidth / 2))),
    paint,
  );
}

void _paintSunkenShade(Canvas canvas, Rect rect, BorderRadius borderRadius, Color? shade, double inset) {
  if (shade == null || shade.a == 0 || rect.isEmpty) return;
  final inner = borderRadius.toRRect(rect).deflate(inset);
  if (inner.isEmpty) return;
  final stop = (5 / rect.height).clamp(.05, .5);
  final paint = Paint()
    ..shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: [0, stop],
      colors: [shade, shade.withValues(alpha: 0)],
    ).createShader(rect);
  canvas.save();
  canvas.clipRRect(inner);
  canvas.drawRect(rect, paint);
  canvas.restore();
}

List<Color>? _lerpRing(List<Color>? a, Color aFallback, List<Color>? b, Color bFallback, double t) {
  if (a == null && b == null) return null;
  if (t <= 0) return a;
  if (t >= 1) return b;
  final from = a ?? List.filled(b!.length, aFallback);
  final to = b ?? List.filled(a!.length, bFallback);
  if (from.length != to.length) return t < .5 ? a : b;
  return [for (var i = 0; i < from.length; i++) Color.lerp(from[i], to[i], t)!];
}

class _Ring extends CustomPainter {
  const _Ring(this.colors, this.radius);

  final List<Color> colors;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) => _paintRing(canvas, Offset.zero & size, radius, colors);

  @override
  bool shouldRepaint(_Ring old) => old.radius != radius || !listEquals(old.colors, colors);
}

/// Paints the sunken top inner shade and optional etched rim for non-text form controls.
class SunkenRingPainter extends CustomPainter {
  const SunkenRingPainter({required this.radius, this.ring, this.shade, this.inset = 1});

  final double radius;
  final List<Color>? ring;
  final Color? shade;
  final double inset;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (rect.isEmpty) return;
    _paintSunkenShade(canvas, rect, BorderRadius.circular(radius), shade, inset);
    if (ring case final colors?) _paintRing(canvas, rect, radius, colors);
  }

  @override
  bool shouldRepaint(SunkenRingPainter old) =>
      old.radius != radius || old.inset != inset || old.shade != shade || !listEquals(old.ring, ring);
}

/// An [OutlineInputBorder] that adds a sunken top shade and optional etched vertical rim in layered styles.
class SunkenInputBorder extends OutlineInputBorder {
  const SunkenInputBorder({super.borderSide, super.borderRadius, super.gapPadding, this.ring, this.shade});

  final List<Color>? ring;
  final Color? shade;

  @override
  SunkenInputBorder copyWith({
    BorderSide? borderSide,
    BorderRadius? borderRadius,
    double? gapPadding,
    List<Color>? ring,
    Color? shade,
  }) => SunkenInputBorder(
    borderSide: borderSide ?? this.borderSide,
    borderRadius: borderRadius ?? this.borderRadius,
    gapPadding: gapPadding ?? this.gapPadding,
    ring: ring ?? this.ring,
    shade: shade ?? this.shade,
  );

  @override
  SunkenInputBorder scale(double t) => SunkenInputBorder(
    borderSide: borderSide.scale(t),
    borderRadius: borderRadius * t,
    gapPadding: gapPadding * t,
    ring: ring,
    shade: shade,
  );

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is OutlineInputBorder) {
      final aRing = a is SunkenInputBorder ? a.ring : null;
      final aShade = a is SunkenInputBorder ? a.shade : null;
      return SunkenInputBorder(
        borderSide: BorderSide.lerp(a.borderSide, borderSide, t),
        borderRadius: BorderRadius.lerp(a.borderRadius, borderRadius, t)!,
        gapPadding: a.gapPadding + (gapPadding - a.gapPadding) * t,
        ring: _lerpRing(aRing, a.borderSide.color, ring, borderSide.color, t),
        shade: Color.lerp(aShade, shade, t),
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is SunkenInputBorder) return b.lerpFrom(this, t);
    if (b is OutlineInputBorder) {
      return SunkenInputBorder(
        borderSide: BorderSide.lerp(borderSide, b.borderSide, t),
        borderRadius: BorderRadius.lerp(borderRadius, b.borderRadius, t)!,
        gapPadding: gapPadding + (b.gapPadding - gapPadding) * t,
        ring: _lerpRing(ring, borderSide.color, null, b.borderSide.color, t),
        shade: Color.lerp(shade, null, t),
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0.0,
    double gapPercentage = 0.0,
    TextDirection? textDirection,
  }) {
    if (rect.isEmpty) return;
    final resolved = borderRadius.resolve(textDirection);
    _paintSunkenShade(canvas, rect, resolved, shade, borderSide.width);
    if (ring case final colors? when gapExtent == 0.0) {
      _paintRing(canvas, rect, resolved.topLeft.x, colors, strokeWidth: borderSide.width);
      return;
    }
    super.paint(
      canvas,
      rect,
      gapStart: gapStart,
      gapExtent: gapExtent,
      gapPercentage: gapPercentage,
      textDirection: textDirection,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SunkenInputBorder && super == other && listEquals(other.ring, ring) && other.shade == shade;

  @override
  int get hashCode => Object.hash(super.hashCode, ring == null ? null : Object.hashAll(ring!), shade);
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
    final glass = tokens.glass;
    final radius = glass ? 10.0 : (widget.borderRadius?.topLeft.x ?? 7);
    final fill = selected
        ? List.filled(
            2,
            primary.withValues(alpha: (glass ? (dark ? .2 : .11) : (dark ? .18 : .09)) + (hover ? .03 : 0)),
          )
        : glass
        ? List.filled(2, Colors.white.withValues(alpha: dark ? .07 : .48))
        : List.filled(2, Theme.of(context).colorScheme.onSurface.withValues(alpha: dark ? .07 : .045));
    final ring = selected
        ? List.filled(2, primary.withValues(alpha: dark ? .52 : .4))
        : glass
        ? [Colors.white.withValues(alpha: dark ? .2 : .85), Colors.white.withValues(alpha: dark ? .05 : .25)]
        : List.filled(2, Colors.transparent);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Stack(
        fit: StackFit.passthrough,
        // A negative inset lets the surface reach past the child.
        clipBehavior: Clip.none,
        children: [
          if (selected || hover)
            Positioned.fill(
              left: widget.inset.left,
              right: widget.inset.right,
              top: widget.inset.top,
              bottom: widget.inset.bottom,
              child: RaisedSurface(
                radius: radius,
                // Flat tints, no shadow: a light accent wash with a crisp accent edge; neutral/glass on hover.
                shadows: const [],
                fill: fill,
                ring: ring,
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
    if (t.glass) {
      final r = t.glassRadius(radius);
      // Stroke the etched rim on top so it never tints the translucent glass interior.
      return CustomPaint(
        foregroundPainter: _Ring(t.sunkenRing, r),
        child: Container(
          width: width,
          height: height,
          padding: const EdgeInsets.all(1),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(r), color: fill ?? t.sunkenFill),
          foregroundDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(r),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, shadeStop],
              colors: [t.sunkenShade, t.sunkenShade.withValues(alpha: 0)],
            ),
          ),
          child: Container(padding: padding, child: child),
        ),
      );
    }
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
