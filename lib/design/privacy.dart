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

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PrivacyScope>()?.enabled ?? false;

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

const _frostedCloudBlur = MaskFilter.blur(BlurStyle.normal, 4.0);
const _frostedGrainBlur = MaskFilter.blur(BlurStyle.normal, 2.2);

/// Paints a soft, borderless, unrounded frosted-glass mosaic haze over [rect] that completely
/// obscures underlying characters while keeping GPU cost O(1) via constant-sigma blur passes.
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

  final vInset = rect.height * 0.12;
  final band = Rect.fromLTRB(rect.left, rect.top + vInset, rect.right, rect.bottom - vInset);
  if (band.height < 1 || band.width < 1) return;

  // 1. Opaque-cored Gaussian-blurred frosted cloud (1 constant-sigma blur draw; hides anything beneath).
  final edgeFrac = (math.min(6.0, band.width * 0.22) / band.width).clamp(0.04, 0.30);
  final coreAlpha = (dark ? 0.90 : 0.94) * progress;
  final edgeAlpha = (dark ? 0.42 : 0.46) * progress;
  final cloudPaint = Paint()
    ..shader = LinearGradient(
      colors: [
        veilColor.withValues(alpha: edgeAlpha),
        veilColor.withValues(alpha: coreAlpha),
        veilColor.withValues(alpha: coreAlpha),
        veilColor.withValues(alpha: edgeAlpha),
      ],
      stops: [0.0, edgeFrac, 1.0 - edgeFrac, 1.0],
    ).createShader(band)
    ..maskFilter = _frostedCloudBlur;
  canvas.drawRect(band, cloudPaint);

  // 2. Blurred frosted bokeh / mosaic strips (2-3 constant-sigma blur draws instead of per-cell loops).
  final rows = band.height >= 9.0 ? 3 : 2;
  final rowHeight = band.height / rows;
  final stopsCount = (band.width / 8.0).round().clamp(5, 22);
  final stripPaint = Paint()
    ..style = PaintingStyle.fill
    ..maskFilter = _frostedGrainBlur;

  for (var row = 0; row < rows; row++) {
    final top = band.top + row * rowHeight - (row > 0 ? 0.8 : 0.0);
    final bottom = band.top + (row + 1) * rowHeight + (row < rows - 1 ? 0.8 : 0.0);
    final strip = Rect.fromLTRB(band.left, top, band.right, bottom);
    final vFade = rows == 3 && row == 1 ? 1.0 : 0.68;

    final colors = <Color>[baseColor.withValues(alpha: 0.0)];
    final stops = <double>[0.0];
    for (var i = 1; i < stopsCount - 1; i++) {
      final t = i / (stopsCount - 1);
      final edgeDist = math.min(t, 1.0 - t);
      final hFade = (edgeDist / 0.16).clamp(0.24, 1.0);
      final hash = ((i * 73 + row * 41 + seed) ^ (i * 17 + row * 7)) & 0xF;
      final useAccent = hash == 3 || hash == 11;
      final useLight = hash == 5 || hash == 13;
      final level = switch (hash & 0x3) {
        0 => dark ? 0.10 : 0.08,
        1 => dark ? 0.20 : 0.16,
        2 => dark ? 0.30 : 0.24,
        _ => dark ? 0.38 : 0.30,
      };
      final tone = useLight
          ? Colors.white
          : useAccent
          ? accentColor
          : baseColor;
      final alpha = (useLight ? (dark ? 0.14 : 0.42) : level) * progress * hFade * vFade;
      colors.add(tone.withValues(alpha: alpha));
      stops.add(t);
    }
    colors.add(baseColor.withValues(alpha: 0.0));
    stops.add(1.0);

    stripPaint.shader = LinearGradient(colors: colors, stops: stops).createShader(strip);
    canvas.drawRect(strip, stripPaint);
  }

  // 3. Soft frosted glass surface sheen (blurred so no sharp rect edge shows).
  final sheenAlpha = (dark ? 0.08 : 0.24) * progress;
  final sheenPaint = Paint()
    ..shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Colors.white.withValues(alpha: sheenAlpha),
        Colors.white.withValues(alpha: 0.0),
      ],
    ).createShader(band)
    ..maskFilter = _frostedGrainBlur;
  canvas.drawRect(band, sheenPaint);
}

typedef _MaskedRange = ({int start, int end, int seed});
typedef _MosaicBox = ({Rect rect, int seed});

/// Caches laid-out masked span rectangles across animation frames and repaints so toggling or
/// scrolling never re-runs [TextPainter.layout] when the text and bounds are unchanged.
class _MosaicBoxCache {
  Object? key;
  List<_MosaicBox> boxes = const [];

  void clear() {
    key = null;
    boxes = const [];
  }
}

/// Paints the feathered mosaic directly over the laid-out boxes of masked `TextSpan` ranges,
/// preserving native wrapping and ellipsis without atomic `WidgetSpan` boxes.
class _PrivacyTextMosaicPainter extends CustomPainter {
  _PrivacyTextMosaicPainter({
    required this.layoutKey,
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
    required this.cache,
  }) : super(repaint: progress);

  final Object layoutKey;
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
  final Animation<double> progress;
  final _MosaicBoxCache cache;

  List<_MosaicBox> _resolveBoxes(Size size) {
    final nextKey = (size, layoutKey, textDirection, textAlign, textScaler, maxLines, ellipsis);
    if (cache.key == nextKey) return cache.boxes;

    final resolved = <_MosaicBox>[];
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
          resolved.add((rect: Rect.fromLTRB(left, top, right, bottom), seed: range.seed));
        }
      }
    } finally {
      tp.dispose();
    }
    cache.key = nextKey;
    cache.boxes = resolved;
    return resolved;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = progress.value;
    if (t <= 0.01 || ranges.isEmpty || size.isEmpty) return;
    for (final box in _resolveBoxes(size)) {
      _paintFeatheredMosaic(
        canvas,
        box.rect,
        veilColor: veilColor,
        baseColor: baseColor,
        accentColor: accentColor,
        dark: dark,
        progress: t,
        seed: box.seed,
      );
    }
  }

  @override
  bool shouldRepaint(_PrivacyTextMosaicPainter old) =>
      old.progress != progress ||
      old.layoutKey != layoutKey ||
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
  AnimationController? _controller;
  final _boxCache = _MosaicBoxCache();
  late List<PrivacySegment> _segments;
  late bool _hasSensitive;
  late String _maskedFullText;
  bool _initialized = false;
  bool _targetMasked = false;
  bool _showStars = false;
  bool _showOverlay = false;
  bool _syncing = false;

  void _updateSegments() {
    _segments = splitPrivacySegments(widget.text, maskAll: widget.maskAll);
    _hasSensitive = _segments.any((s) => s.isMasked);
    if (!_hasSensitive) {
      _maskedFullText = widget.text;
    } else {
      final buffer = StringBuffer();
      for (final segment in _segments) {
        buffer.write(segment.displayMasked);
      }
      _maskedFullText = buffer.toString();
    }
    _boxCache.clear();
  }

  @override
  void initState() {
    super.initState();
    _updateSegments();
  }

  void _onTick() {
    if (_syncing || !mounted) return;
    final value = _controller?.value ?? 0.0;
    final nextStars = _targetMasked || value > 0.45;
    final nextOverlay = _targetMasked || value > 0.0;
    if (nextStars != _showStars || nextOverlay != _showOverlay) {
      setState(() {
        _showStars = nextStars;
        _showOverlay = nextOverlay;
      });
    }
  }

  void _syncAnimation(BuildContext context) {
    final next = widget.masked ?? PrivacyScope.of(context);
    final controller = _controller ??= AnimationController(vsync: this)..addListener(_onTick);
    _syncing = true;
    try {
      if (!_initialized) {
        _initialized = true;
        _targetMasked = next;
        _showStars = next;
        _showOverlay = next;
        controller.value = next ? 1.0 : 0.0;
        return;
      }
      if (next == _targetMasked) return;
      _targetMasked = next;
      final duration = Motion.of(context, Motion.normal);
      if (duration == Duration.zero) {
        _showStars = next;
        _showOverlay = next;
        controller.value = next ? 1.0 : 0.0;
      } else {
        _showStars = next || controller.value > 0.45;
        _showOverlay = next || controller.value > 0.0;
        controller.animateTo(next ? 1.0 : 0.0, duration: duration, curve: next ? Motion.enter : Motion.exit);
      }
    } finally {
      _syncing = false;
    }
  }

  @override
  void didUpdateWidget(PrivacyText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.maskAll != widget.maskAll) {
      _updateSegments();
      if (!_hasSensitive) {
        _controller?.stop();
        _initialized = false;
        _targetMasked = false;
        _showStars = false;
        _showOverlay = false;
      }
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget plain() => widget.selectable
        ? SelectableText(widget.text, style: widget.style, maxLines: widget.maxLines, textAlign: widget.textAlign)
        : Text(
            widget.text,
            style: widget.style,
            maxLines: widget.maxLines,
            overflow: widget.overflow,
            textAlign: widget.textAlign,
          );

    if (!_hasSensitive) return plain();

    _syncAnimation(context);
    if (!_showOverlay) return plain();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final resolvedStyle = DefaultTextStyle.of(context).style.merge(widget.style);
    // Keep equal-length `*` spans for layout, wrapping, ellipsis and semantics, but hide their glyphs
    // completely beneath the frosted mosaic so crisp characters never bleed through.
    final maskedSpanStyle = _showStars ? resolvedStyle.copyWith(color: Colors.transparent) : resolvedStyle;

    final displayChildren = <TextSpan>[];
    final layoutChildren = <TextSpan>[];
    final ranges = <_MaskedRange>[];
    var offset = 0;

    for (final segment in _segments) {
      if (!segment.isMasked) {
        displayChildren.add(TextSpan(text: segment.text, style: resolvedStyle));
        layoutChildren.add(TextSpan(text: segment.text, style: resolvedStyle));
        offset += segment.text.length;
      } else {
        final shown = _showStars ? segment.displayMasked : segment.text;
        displayChildren.add(TextSpan(text: shown, style: maskedSpanStyle));
        layoutChildren.add(TextSpan(text: shown, style: resolvedStyle));
        ranges.add((start: offset, end: offset + shown.length, seed: segment.text.length * 19 + offset * 7));
        offset += shown.length;
      }
    }

    final overflow = widget.overflow ?? TextOverflow.clip;
    final textAlign = widget.textAlign ?? TextAlign.start;
    final semanticText = _targetMasked ? _maskedFullText : widget.text;

    return Semantics(
      label: semanticText,
      excludeSemantics: true,
      child: CustomPaint(
        foregroundPainter: _PrivacyTextMosaicPainter(
          layoutKey: (widget.text, widget.maskAll, _showStars, resolvedStyle),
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
          progress: _controller!,
          cache: _boxCache,
        ),
        child: Text.rich(
          TextSpan(children: displayChildren),
          maxLines: widget.maxLines,
          overflow: overflow,
          textAlign: textAlign,
        ),
      ),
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
  late var _hasSensitive = _computeSensitive();

  bool _computeSensitive() => widget.maskAll ? widget.text.isNotEmpty : containsSensitive(widget.text);

  @override
  void didUpdateWidget(PrivacyRevealText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.maskAll != widget.maskAll) {
      _hasSensitive = _computeSensitive();
      if (_revealed) _revealed = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final privacy = _hasSensitive && PrivacyScope.of(context);
    if (!privacy && _revealed) _revealed = false;
    final canReveal = privacy && _hasSensitive;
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
    this.suffixButtons = 1,
  });

  final TextEditingController controller;
  final InputDecoration decoration;

  /// How many buttons the decoration's suffix holds; the veil ends before them.
  final int suffixButtons;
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
        suffixIcon: existingSuffix == null ? eye : Row(mainAxisSize: MainAxisSize.min, children: [eye, existingSuffix]),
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
      style: obscured ? const TextStyle(color: Colors.transparent) : null,
      enableSuggestions: !obscured,
      decoration: decoration,
      validator: widget.validator,
      onChanged: widget.onChanged,
      onFieldSubmitted: widget.onFieldSubmitted,
    );

    if (!active) return field;

    final leftInset = widget.decoration.prefixIcon != null ? 40.0 : 10.0;
    final rightInset = WorkspaceSize.control * (existingSuffix == null ? 1 : 1 + widget.suffixButtons) + 4.0;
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
