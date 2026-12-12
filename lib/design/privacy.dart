import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../foundation/privacy.dart';
import '../l10n/app_localizations.dart';
import 'theme.dart';

/// Carries the user's Privacy Mode switch across the widget tree, including dialogs and overlays
/// (docs/UI.md §1). Defaults to false when absent (for example in isolated widget tests).
class PrivacyScope extends InheritedWidget {
  const PrivacyScope({super.key, required this.enabled, required super.child});

  final bool enabled;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PrivacyScope>()?.enabled ?? false;

  static String mask(BuildContext context, String text, {bool maskAll = false}) =>
      of(context) ? maskSensitiveText(text, maskAll: maskAll) : text;

  @override
  bool updateShouldNotify(PrivacyScope oldWidget) => enabled != oldWidget.enabled;
}

/// Compact eye toggle shown only while Privacy Mode is active to temporarily reveal masked content.
class PrivacyEyeButton extends StatelessWidget {
  const PrivacyEyeButton({
    super.key,
    required this.revealed,
    required this.onPressed,
    this.iconSize = 15,
    this.buttonSize = 24,
  });

  final bool revealed;
  final VoidCallback onPressed;
  final double iconSize;
  final double buttonSize;

  @override
  Widget build(BuildContext context) {
    final l = Localizations.of<AppLocalizations>(context, AppLocalizations);
    final tooltip = revealed ? (l?.privacyHide ?? 'Hide') : (l?.privacyReveal ?? 'Temporarily show');
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      constraints: BoxConstraints.tightFor(width: buttonSize, height: buttonSize),
      style: IconButton.styleFrom(minimumSize: Size.square(buttonSize), padding: EdgeInsets.zero),
      iconSize: iconSize,
      onPressed: onPressed,
      icon: AnimatedSwitcher(
        duration: Motion.of(context, Motion.quick),
        child: Icon(
          revealed ? AppIcons.visibility_off_outlined : AppIcons.visibility_outlined,
          key: ValueKey(revealed),
        ),
      ),
    );
  }
}

TextStyle _blurredTextStyle(TextStyle base, Color color, double sigma) {
  final paint = Paint()..color = color;
  if (sigma > 0.05) {
    paint.maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
  }
  return TextStyle(
    inherit: base.inherit,
    foreground: paint,
    backgroundColor: base.backgroundColor,
    fontSize: base.fontSize,
    fontWeight: base.fontWeight,
    fontStyle: base.fontStyle,
    letterSpacing: base.letterSpacing,
    wordSpacing: base.wordSpacing,
    textBaseline: base.textBaseline,
    height: base.height,
    leadingDistribution: base.leadingDistribution,
    locale: base.locale,
    shadows: base.shadows,
    fontFeatures: base.fontFeatures,
    fontVariations: base.fontVariations,
    decoration: base.decoration,
    decorationColor: base.decorationColor,
    decorationStyle: base.decorationStyle,
    decorationThickness: base.decorationThickness,
    fontFamily: base.fontFamily,
    fontFamilyFallback: base.fontFamilyFallback,
  );
}

/// Paints a soft, borderless, unrounded Gaussian-blurred mosaic haze over [rect] so masked spans
/// dissolve organically into the background with no hard box edge or rounded pill border.
void _paintFeatheredMosaic(
  Canvas canvas,
  Rect rect, {
  required Color veilColor,
  required Color baseColor,
  required Color accentColor,
  required bool dark,
  required double progress,
  required int seed,
}) {
  if (progress <= 0.01 || rect.width < 1 || rect.height < 1) return;

  final vInset = rect.height * 0.14;
  final band = Rect.fromLTRB(rect.left, rect.top + vInset, rect.right, rect.bottom - vInset);
  if (band.height < 1 || band.width < 1) return;

  // 1. Soft feathered Gaussian-blurred atmospheric veil with faded horizontal edges (no border, no radius).
  final edgeFrac = (math.min(6.0, band.width * 0.25) / band.width).clamp(0.05, 0.35);
  final veilAlpha = (dark ? 0.28 : 0.22) * progress;
  final veilPaint = Paint()
    ..shader = LinearGradient(
      colors: [
        veilColor.withValues(alpha: veilAlpha * 0.18),
        veilColor.withValues(alpha: veilAlpha),
        veilColor.withValues(alpha: veilAlpha),
        veilColor.withValues(alpha: veilAlpha * 0.18),
      ],
      stops: [0.0, edgeFrac, 1.0 - edgeFrac, 1.0],
    ).createShader(band)
    ..maskFilter = MaskFilter.blur(BlurStyle.normal, 4.0 * progress);
  canvas.drawRect(band, veilPaint);

  // 2. Softly blurred micro-mosaic cells that feather smoothly toward the outer edges.
  const cell = 3.6;
  final cols = (band.width / cell).ceil();
  final rows = (band.height / cell).ceil();
  final fadeSpan = math.min(6.0, band.width * 0.28);
  final cellPaint = Paint()
    ..style = PaintingStyle.fill
    ..maskFilter = MaskFilter.blur(BlurStyle.normal, 2.3 * progress);

  for (var row = 0; row < rows; row++) {
    final top = band.top + row * cell;
    final bottom = math.min(top + cell, band.bottom);
    final vCenter = (top + bottom) * 0.5 - band.top;
    final vDist = math.min(vCenter, band.height - vCenter);
    final vFade = band.height <= 4 ? 1.0 : (vDist / (band.height * 0.35)).clamp(0.45, 1.0);
    for (var col = 0; col < cols; col++) {
      final left = band.left + col * cell;
      final right = math.min(left + cell, band.right);
      final hCenter = (left + right) * 0.5 - band.left;
      final hDist = math.min(hCenter, band.width - hCenter);
      final hFade = fadeSpan <= 0 ? 1.0 : (hDist / fadeSpan).clamp(0.22, 1.0);
      final hash = ((col * 73 + row * 37 + seed) ^ (col * 13)) & 0xF;
      final useAccent = hash == 3 || hash == 11;
      final level = switch (hash & 0x3) {
        0 => dark ? 0.06 : 0.045,
        1 => dark ? 0.12 : 0.09,
        2 => dark ? 0.18 : 0.135,
        _ => dark ? 0.22 : 0.17,
      };
      cellPaint.color = (useAccent ? accentColor : baseColor).withValues(alpha: level * progress * hFade * vFade);
      canvas.drawRect(Rect.fromLTRB(left, top, right, bottom), cellPaint);
    }
  }
}

typedef _MaskedRange = ({int start, int end, int seed});

/// Paints the feathered Gaussian-blurred mosaic directly over the laid-out boxes of masked `TextSpan`
/// ranges, preserving native wrapping and ellipsis without atomic `WidgetSpan` boxes.
class _PrivacyTextMosaicPainter extends CustomPainter {
  const _PrivacyTextMosaicPainter({
    required this.layoutSpan,
    required this.ranges,
    required this.textDirection,
    required this.textAlign,
    required this.textScaler,
    required this.maxLines,
    required this.ellipsis,
    required this.veilColor,
    required this.baseColor,
    required this.accentColor,
    required this.dark,
    required this.progress,
  });

  final TextSpan layoutSpan;
  final List<_MaskedRange> ranges;
  final TextDirection textDirection;
  final TextAlign textAlign;
  final TextScaler textScaler;
  final int? maxLines;
  final String? ellipsis;
  final Color veilColor;
  final Color baseColor;
  final Color accentColor;
  final bool dark;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0.01 || ranges.isEmpty || size.isEmpty) return;
    final tp = TextPainter(
      text: layoutSpan,
      textDirection: textDirection,
      textAlign: textAlign,
      textScaler: textScaler,
      maxLines: maxLines,
      ellipsis: ellipsis,
    )..layout(minWidth: size.width, maxWidth: size.width + 0.5);
    try {
      for (final range in ranges) {
        final boxes = tp.getBoxesForSelection(TextSelection(baseOffset: range.start, extentOffset: range.end));
        for (final box in boxes) {
          final left = box.left.clamp(0.0, size.width);
          final right = box.right.clamp(0.0, size.width);
          final top = box.top.clamp(0.0, size.height);
          final bottom = box.bottom.clamp(0.0, size.height);
          if (right - left < 1 || bottom - top < 1) continue;
          _paintFeatheredMosaic(
            canvas,
            Rect.fromLTRB(left, top, right, bottom),
            veilColor: veilColor,
            baseColor: baseColor,
            accentColor: accentColor,
            dark: dark,
            progress: progress,
            seed: range.seed,
          );
        }
      }
    } finally {
      tp.dispose();
    }
  }

  @override
  bool shouldRepaint(_PrivacyTextMosaicPainter old) =>
      old.progress != progress ||
      old.layoutSpan != layoutSpan ||
      old.textDirection != textDirection ||
      old.textAlign != textAlign ||
      old.textScaler != textScaler ||
      old.maxLines != maxLines ||
      old.ellipsis != ellipsis ||
      old.veilColor != veilColor ||
      old.baseColor != baseColor ||
      old.accentColor != accentColor ||
      old.dark != dark ||
      old.ranges.length != ranges.length;
}

class _VeilMosaicPainter extends CustomPainter {
  const _VeilMosaicPainter({
    required this.veilColor,
    required this.baseColor,
    required this.accentColor,
    required this.dark,
    required this.progress,
    required this.seed,
  });

  final Color veilColor;
  final Color baseColor;
  final Color accentColor;
  final bool dark;
  final double progress;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    _paintFeatheredMosaic(
      canvas,
      Offset.zero & size,
      veilColor: veilColor,
      baseColor: baseColor,
      accentColor: accentColor,
      dark: dark,
      progress: progress,
      seed: seed,
    );
  }

  @override
  bool shouldRepaint(_VeilMosaicPainter old) =>
      old.veilColor != veilColor ||
      old.baseColor != baseColor ||
      old.accentColor != accentColor ||
      old.dark != dark ||
      old.progress != progress ||
      old.seed != seed;
}

/// Renders [text], automatically replacing IPv4/IPv6, domain names, and local paths with equal-length
/// `*` overlaid by a soft, borderless, unrounded Gaussian-blurred mosaic with a smooth toggle transition.
class PrivacyText extends StatefulWidget {
  const PrivacyText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.textAlign,
    this.selectable = false,
    this.masked,
    this.maskAll = false,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  final bool selectable;

  /// Explicit override for whether sensitive spans should be masked. When null, follows [PrivacyScope.of].
  final bool? masked;

  /// When true, masks the entire non-empty text whenever privacy masking is active (useful for
  /// individual local path breadcrumb segments that do not contain a root prefix on their own).
  final bool maskAll;

  @override
  State<PrivacyText> createState() => _PrivacyTextState();
}

class _PrivacyTextState extends State<PrivacyText> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this);
  bool _initialized = false;
  bool _targetMasked = false;

  bool _resolveMasked(BuildContext context) => widget.masked ?? PrivacyScope.of(context);

  void _syncAnimation(BuildContext context) {
    final next = _resolveMasked(context);
    if (!_initialized) {
      _initialized = true;
      _targetMasked = next;
      _controller.value = next ? 1.0 : 0.0;
      return;
    }
    if (next == _targetMasked) return;
    _targetMasked = next;
    final duration = Motion.of(context, Motion.normal);
    if (duration == Duration.zero) {
      _controller.value = next ? 1.0 : 0.0;
    } else {
      _controller.animateTo(
        next ? 1.0 : 0.0,
        duration: duration,
        curve: next ? Motion.enter : Motion.exit,
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation(context);
  }

  @override
  void didUpdateWidget(PrivacyText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.masked != widget.masked) _syncAnimation(context);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final segments = splitPrivacySegments(widget.text, maskAll: widget.maskAll);
    final hasSensitive = segments.any((s) => s.isMasked);

    Widget plain() => widget.selectable
        ? SelectableText(widget.text, style: widget.style, maxLines: widget.maxLines, textAlign: widget.textAlign)
        : Text(
            widget.text,
            style: widget.style,
            maxLines: widget.maxLines,
            overflow: widget.overflow,
            textAlign: widget.textAlign,
          );

    if (!hasSensitive) return plain();

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final progress = _controller.value;
        if (!_targetMasked && progress == 0.0) return plain();

        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final dark = theme.brightness == Brightness.dark;
        final resolvedStyle = DefaultTextStyle.of(context).style.merge(widget.style);
        final baseColor = resolvedStyle.color ?? scheme.onSurface;
        final maskedTextColor = Color.lerp(baseColor, scheme.onSurfaceVariant, 0.55 * progress)!
            .withValues(alpha: (baseColor.a * (1.0 - 0.35 * progress)).clamp(0.0, 1.0));
        final maskedSpanStyle = progress > 0.05
            ? _blurredTextStyle(resolvedStyle, maskedTextColor, 3.2 * progress)
            : resolvedStyle;
        final showStars = _targetMasked || progress > 0.45;

        final displayChildren = <TextSpan>[];
        final layoutChildren = <TextSpan>[];
        final ranges = <_MaskedRange>[];
        var offset = 0;

        for (final segment in segments) {
          if (!segment.isMasked) {
            displayChildren.add(TextSpan(text: segment.text, style: resolvedStyle));
            layoutChildren.add(TextSpan(text: segment.text, style: resolvedStyle));
            offset += segment.text.length;
          } else {
            final shown = showStars ? segment.displayMasked : segment.text;
            displayChildren.add(TextSpan(text: shown, style: maskedSpanStyle));
            layoutChildren.add(TextSpan(text: shown, style: resolvedStyle));
            ranges.add((start: offset, end: offset + shown.length, seed: segment.text.length * 19 + offset * 7));
            offset += shown.length;
          }
        }

        final overflow = widget.overflow ?? TextOverflow.clip;
        final textAlign = widget.textAlign ?? TextAlign.start;
        final semanticText = _targetMasked ? maskSensitiveText(widget.text, maskAll: widget.maskAll) : widget.text;

        return Semantics(
          label: semanticText,
          excludeSemantics: true,
          child: CustomPaint(
            foregroundPainter: _PrivacyTextMosaicPainter(
              layoutSpan: TextSpan(children: layoutChildren),
              ranges: ranges,
              textDirection: Directionality.of(context),
              textAlign: textAlign,
              textScaler: MediaQuery.textScalerOf(context),
              maxLines: widget.maxLines,
              ellipsis: overflow == TextOverflow.ellipsis ? '\u2026' : null,
              veilColor: scheme.surfaceContainerHighest,
              baseColor: scheme.onSurface,
              accentColor: scheme.primary,
              dark: dark,
              progress: progress,
            ),
            child: Text.rich(
              TextSpan(children: displayChildren),
              maxLines: widget.maxLines,
              overflow: overflow,
              textAlign: textAlign,
            ),
          ),
        );
      },
    );
  }
}

/// Renders [text] with sensitive spans automatically masked via [PrivacyText] when [PrivacyScope] is
/// enabled, adding a temporary reveal eye icon ONLY when Privacy Mode is on and [text] contains
/// sensitive content.
class PrivacyRevealText extends StatefulWidget {
  const PrivacyRevealText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.selectable = false,
    this.expand = false,
    this.maskAll = false,
    this.trailing,
    this.eyeButtonKey,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final bool selectable;

  /// Whether the text widget should expand horizontally inside the row when an eye button or
  /// [trailing] widget is present.
  final bool expand;
  final bool maskAll;
  final Widget? trailing;
  final Key? eyeButtonKey;

  @override
  State<PrivacyRevealText> createState() => _PrivacyRevealTextState();
}

class _PrivacyRevealTextState extends State<PrivacyRevealText> {
  var _revealed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!PrivacyScope.of(context) && _revealed) _revealed = false;
  }

  @override
  void didUpdateWidget(PrivacyRevealText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text && _revealed) _revealed = false;
  }

  @override
  Widget build(BuildContext context) {
    final privacy = PrivacyScope.of(context);
    final hasSensitive = widget.maskAll ? widget.text.isNotEmpty : containsSensitive(widget.text);
    final canReveal = privacy && hasSensitive;
    final textWidget = PrivacyText(
      widget.text,
      style: widget.style,
      maxLines: widget.maxLines,
      overflow: widget.overflow,
      selectable: widget.selectable,
      maskAll: widget.maskAll,
      masked: canReveal && !_revealed,
    );

    if (!canReveal && widget.trailing == null) return textWidget;

    final textChild = widget.expand ? Expanded(child: textWidget) : Flexible(child: textWidget);
    return Row(
      mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        textChild,
        if (canReveal) ...[
          const SizedBox(width: Space.xs),
          PrivacyEyeButton(
            key: widget.eyeButtonKey,
            revealed: _revealed,
            onPressed: () => setState(() => _revealed = !_revealed),
          ),
        ],
        ?widget.trailing,
      ],
    );
  }
}

/// A [TextFormField] that obscures its contents with `*` plus an animated, borderless, unrounded
/// feathered Gaussian-blurred mosaic overlay and offers a temporary eye toggle ONLY while Privacy
/// Mode is enabled. Any existing [decoration.suffixIcon] (such as a file/folder picker button) is
/// preserved beside the eye toggle.
class PrivacyTextFormField extends StatefulWidget {
  const PrivacyTextFormField({
    super.key,
    required this.controller,
    required this.decoration,
    this.validator,
    this.enabled = true,
    this.autofocus = false,
    this.keyboardType,
    this.autocorrect = false,
    this.onChanged,
    this.onFieldSubmitted,
    this.onlyWhenSensitive = false,
    this.eyeButtonKey,
  });

  final TextEditingController controller;
  final InputDecoration decoration;
  final FormFieldValidator<String>? validator;
  final bool enabled;
  final bool autofocus;
  final TextInputType? keyboardType;
  final bool autocorrect;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onFieldSubmitted;
  final bool onlyWhenSensitive;
  final Key? eyeButtonKey;

  @override
  State<PrivacyTextFormField> createState() => _PrivacyTextFormFieldState();
}

class _PrivacyTextFormFieldState extends State<PrivacyTextFormField> {
  var _revealed = false;
  var _hadSensitive = false;
  var _hadText = false;

  @override
  void initState() {
    super.initState();
    _hadSensitive = containsSensitive(widget.controller.text);
    _hadText = widget.controller.text.isNotEmpty;
    widget.controller.addListener(_textChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!PrivacyScope.of(context) && _revealed) _revealed = false;
  }

  @override
  void didUpdateWidget(PrivacyTextFormField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_textChanged);
      widget.controller.addListener(_textChanged);
      _hadSensitive = containsSensitive(widget.controller.text);
      _hadText = widget.controller.text.isNotEmpty;
      _revealed = false;
    }
  }

  void _textChanged() {
    final hasText = widget.controller.text.isNotEmpty;
    final hasSensitive = containsSensitive(widget.controller.text);
    final changed = hasText != _hadText || (widget.onlyWhenSensitive && hasSensitive != _hadSensitive);
    _hadText = hasText;
    if (widget.onlyWhenSensitive && hasSensitive != _hadSensitive) {
      _hadSensitive = hasSensitive;
      if (!hasSensitive) _revealed = false;
    }
    if (changed && mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_textChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final privacy = PrivacyScope.of(context);
    final active = privacy && (!widget.onlyWhenSensitive || containsSensitive(widget.controller.text));
    final obscured = active && !_revealed;
    final showVeil = obscured && widget.controller.text.isNotEmpty;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final existingSuffix = widget.decoration.suffixIcon;

    final InputDecoration decoration;
    if (active) {
      final eye = PrivacyEyeButton(
        key: widget.eyeButtonKey,
        revealed: _revealed,
        iconSize: 18,
        buttonSize: WorkspaceSize.control,
        onPressed: () => setState(() => _revealed = !_revealed),
      );
      decoration = widget.decoration.copyWith(
        suffixIcon: existingSuffix == null
            ? eye
            : Row(mainAxisSize: MainAxisSize.min, children: [eye, existingSuffix]),
        suffixIconConstraints: BoxConstraints(
          minWidth: existingSuffix == null ? WorkspaceSize.control : WorkspaceSize.control * 2,
          minHeight: WorkspaceSize.control,
        ),
      );
    } else {
      decoration = widget.decoration;
    }

    final field = TextFormField(
      controller: widget.controller,
      enabled: widget.enabled,
      autofocus: widget.autofocus,
      keyboardType: widget.keyboardType,
      autocorrect: widget.autocorrect,
      obscureText: obscured,
      obscuringCharacter: '*',
      enableSuggestions: !obscured,
      decoration: decoration,
      validator: widget.validator,
      onChanged: widget.onChanged,
      onFieldSubmitted: widget.onFieldSubmitted,
    );

    if (!active) return field;

    final leftInset = widget.decoration.prefixIcon != null ? 40.0 : 10.0;
    final rightInset = (existingSuffix == null ? WorkspaceSize.control : WorkspaceSize.control * 2) + 4.0;
    final desiredWidth = widget.controller.text.length * 7.2 + 6.0;

    return Stack(
      children: [
        field,
        Positioned(
          left: leftInset,
          right: rightInset,
          top: 7,
          height: 20,
          child: IgnorePointer(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final maxW = constraints.maxWidth;
                if (maxW <= 4) return const SizedBox.shrink();
                final veilWidth = desiredWidth.clamp(math.min(20.0, maxW), maxW).toDouble();
                return Align(
                  alignment: Alignment.centerLeft,
                  child: TweenAnimationBuilder<double>(
                    tween: Tween(end: showVeil ? 1.0 : 0.0),
                    duration: Motion.of(context, Motion.normal),
                    curve: showVeil ? Motion.enter : Motion.exit,
                    builder: (context, t, _) {
                      if (t <= 0.01) return const SizedBox.shrink();
                      return SizedBox(
                        width: veilWidth,
                        height: 18,
                        child: CustomPaint(
                          painter: _VeilMosaicPainter(
                            veilColor: scheme.surfaceContainerHighest,
                            baseColor: scheme.onSurface,
                            accentColor: scheme.primary,
                            dark: dark,
                            progress: t,
                            seed: 29 + widget.controller.text.length * 7,
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
