import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// Focus, hover and keyboard activation for the hand-drawn controls below.
class _Pressable extends StatefulWidget {
  const _Pressable({required this.onTap, required this.builder, this.radius = Radii.pill});

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hovered, bool focused) builder;
  final double radius;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  var _hovered = false, _focused = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    enabled: widget.onTap != null,
    mouseCursor: widget.onTap == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
    onShowHoverHighlight: (v) => setState(() => _hovered = v),
    onShowFocusHighlight: (v) => setState(() => _focused = v),
    actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap?.call())},
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    },
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      child: widget.builder(context, widget.onTap != null && _hovered, widget.onTap != null && _focused),
    ),
  );
}

BoxBorder? _ring(BuildContext context, bool focused, double gap) =>
    focused ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2) : null;

class AppSwitch extends StatelessWidget {
  const AppSwitch({super.key, required this.value, required this.onChanged, this.semanticLabel});

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onChanged != null;
    final palette = BrandPalette.of(context);
    return Semantics(
      label: semanticLabel,
      toggled: value,
      enabled: enabled,
      child: Opacity(
        opacity: enabled ? 1 : .45,
        child: _Pressable(
          onTap: enabled ? () => onChanged!(!value) : null,
          builder: (context, hovered, focused) => StyleTokens.of(context).layered
              ? _LayeredSwitch(value: value, enabled: enabled, hovered: hovered, focused: focused)
              : AnimatedContainer(
                  duration: Motion.of(context, Motion.quick),
                  width: 34,
                  height: 20,
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    color: !enabled
                        ? scheme.outlineVariant
                        : value
                        ? scheme.primary
                        : hovered
                        ? scheme.outline
                        : scheme.outlineVariant,
                    borderRadius: BorderRadius.circular(Radii.pill),
                    border: _ring(context, focused, 2),
                  ),
                  child: AnimatedAlign(
                    duration: Motion.of(context, Motion.normal),
                    curve: Curves.easeOutCubic,
                    alignment: value ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      width: 16,
                      height: 16,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: !enabled ? palette.textMuted : (value ? scheme.onPrimary : Colors.white),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: .18),
                            blurRadius: 2,
                            offset: const Offset(0, 1),
                          ),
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

class AppCheckbox extends StatelessWidget {
  const AppCheckbox({super.key, required this.value, required this.onChanged, this.semanticLabel});

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onChanged != null;
    final palette = BrandPalette.of(context);
    return Semantics(
      label: semanticLabel,
      checked: value,
      enabled: enabled,
      child: Opacity(
        opacity: enabled ? 1 : .45,
        child: _Pressable(
          radius: 5,
          onTap: enabled ? () => onChanged!(!value) : null,
          builder: (context, hovered, focused) => StyleTokens.of(context).layered
              ? _LayeredCheckbox(value: value, enabled: enabled, hovered: hovered, focused: focused)
              : AnimatedContainer(
                  duration: Motion.of(context, Motion.quick),
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: !enabled ? palette.disabledSurface : (value ? scheme.primary : scheme.surface),
                    borderRadius: BorderRadius.circular(4),
                    border: !enabled
                        ? Border.all(color: scheme.outlineVariant)
                        : focused
                        ? Border.all(color: scheme.primary, width: 2)
                        : Border.all(
                            color: value ? scheme.primary : (hovered ? scheme.onSurfaceVariant : scheme.outline),
                          ),
                  ),
                  child: value
                      ? Icon(AppIcons.check_rounded, size: 13, color: enabled ? scheme.onPrimary : palette.textMuted)
                      : null,
                ),
        ),
      ),
    );
  }
}

/// Off track and unchecked well in layered styles: pulled toward the outline in Cumulus, translucent well in Glass.
Color _layeredWell(BuildContext context, bool hovered) {
  final tokens = StyleTokens.of(context);
  final scheme = Theme.of(context).colorScheme;
  final dark = Theme.of(context).brightness == Brightness.dark;
  if (tokens.glass) {
    if (!dark) {
      final base = Color.lerp(Colors.white, scheme.outlineVariant, hovered ? .48 : .32)!;
      return base.withValues(alpha: .65);
    }
    return Color.lerp(
      tokens.sunkenFill,
      hovered ? scheme.outline.withValues(alpha: .45) : scheme.outlineVariant.withValues(alpha: .35),
      .25,
    )!;
  }
  return Color.lerp(tokens.sunkenFill, hovered ? scheme.outline : scheme.outlineVariant, dark ? .45 : .7)!;
}

/// Cumulus switch: a sunken track (accent-filled when on) with a light raised knob.
class _LayeredSwitch extends StatelessWidget {
  const _LayeredSwitch({required this.value, required this.enabled, required this.hovered, required this.focused});

  final bool value, enabled, hovered, focused;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final glass = StyleTokens.of(context).glass;
    final knob = dark ? BrandPalette.of(context).text : Colors.white;
    final track = enabled && value
        ? (glass ? scheme.primary.withValues(alpha: .88) : scheme.primary)
        : _layeredWell(context, hovered && enabled);
    return Container(
      foregroundDecoration: focused
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(Radii.pill),
              border: Border.all(color: scheme.primary, width: 2),
            )
          : null,
      child: TweenAnimationBuilder<Color?>(
        duration: Motion.of(context, Motion.quick),
        tween: ColorTween(end: track),
        builder: (context, color, child) => SunkenSurface(
          width: glass ? 38 : 34,
          height: 20,
          radius: 10,
          padding: const EdgeInsets.all(1),
          fill: color,
          child: child,
        ),
        child: AnimatedAlign(
          duration: Motion.of(context, Motion.normal),
          curve: Curves.easeOutCubic,
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          child: RaisedSurface(
            width: glass ? 20 : 16,
            height: 16,
            radius: 8,
            fill: [knob, knob],
            ring: glass
                ? [Colors.white.withValues(alpha: .95), Colors.black.withValues(alpha: .08)]
                : List.filled(2, Colors.black.withValues(alpha: .08)),
            shadows: [
              BoxShadow(color: Colors.black.withValues(alpha: .18), blurRadius: 2, offset: const Offset(0, 1)),
              BoxShadow(color: Colors.black.withValues(alpha: .1), blurRadius: 5, offset: const Offset(0, 2)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Cumulus checkbox: a sunken well, a raised accent tile once checked.
class _LayeredCheckbox extends StatelessWidget {
  const _LayeredCheckbox({required this.value, required this.enabled, required this.hovered, required this.focused});

  final bool value, enabled, hovered, focused;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final palette = BrandPalette.of(context);
    final color = enabled ? scheme.primary : palette.textMuted;
    final box = value
        ? (enabled
              ? RaisedSurface.accent(
                  color,
                  width: 16,
                  height: 16,
                  radius: 4,
                  alignment: Alignment.center,
                  hovered: hovered,
                  child: Icon(AppIcons.check_rounded, size: 12, color: scheme.onPrimary),
                )
              : RaisedSurface(
                  width: 16,
                  height: 16,
                  radius: 4,
                  alignment: Alignment.center,
                  fill: List.filled(2, color),
                  ring: [Color.lerp(color, Colors.white, .2)!, Color.lerp(color, Colors.black, .14)!],
                  shadows: [
                    BoxShadow(color: Colors.black.withValues(alpha: .15), blurRadius: 2, offset: const Offset(0, 1)),
                  ],
                  child: Icon(AppIcons.check_rounded, size: 12, color: palette.disabledSurface),
                ))
        : SunkenSurface(width: 16, height: 16, radius: 4, fill: _layeredWell(context, hovered && enabled));
    return Container(
      foregroundDecoration: focused
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: scheme.primary, width: 2),
            )
          : null,
      child: box,
    );
  }
}

/// A pill track with a sliding highlight; replaces Material's segmented button.
class AppSegmented<T> extends StatefulWidget {
  const AppSegmented({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
    this.tooltips = const {},
  });

  final Map<T, String> segments, tooltips;
  final T selected;
  final ValueChanged<T>? onChanged;

  @override
  State<AppSegmented<T>> createState() => _AppSegmentedState<T>();
}

class _AppSegmentedState<T> extends State<AppSegmented<T>> {
  final _track = GlobalKey();
  final _segments = <T, GlobalKey>{};

  /// Where the selected segment sits in the track, once laid out; until then the segment draws its own highlight.
  Rect? _thumb;

  void _measure(Duration _) {
    if (!mounted) return;
    final track = _track.currentContext?.findRenderObject() as RenderBox?;
    final segment = _segments[widget.selected]?.currentContext?.findRenderObject() as RenderBox?;
    if (track == null || segment == null || !track.hasSize || !segment.hasSize) return;
    final rect = segment.localToGlobal(Offset.zero, ancestor: track) & segment.size;
    if (rect != _thumb) setState(() => _thumb = rect);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = widget.selected;
    final onChanged = widget.onChanged;
    final enabled = onChanged != null;
    final palette = BrandPalette.of(context);
    _segments.removeWhere((value, _) => !widget.segments.containsKey(value));
    WidgetsBinding.instance.addPostFrameCallback(_measure);
    final fill = BoxDecoration(
      color: enabled ? scheme.surface : scheme.outlineVariant,
      borderRadius: BorderRadius.circular(Radii.pill),
      boxShadow: enabled
          ? [BoxShadow(color: Colors.black.withValues(alpha: .1), blurRadius: 3, offset: const Offset(0, 1))]
          : null,
    );
    final thumb = _thumb;
    final tokens = StyleTokens.of(context);
    final layered = enabled && tokens.layered;
    final glass = enabled && tokens.glass;
    final dark = theme.brightness == Brightness.dark;
    Widget track(Widget child) => layered
        ? SunkenSurface(height: 30, radius: 15, padding: const EdgeInsets.all(1), child: child)
        : Container(
            height: 30,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: enabled
                  ? scheme.surfaceContainerHighest.withValues(alpha: !dark ? 1 : .7)
                  : palette.disabledSurface,
              borderRadius: BorderRadius.circular(Radii.pill),
            ),
            child: child,
          );
    return track(
      Stack(
        key: _track,
        children: [
          if (thumb != null)
            AnimatedPositioned.fromRect(
              rect: thumb,
              duration: Motion.of(context, Motion.normal),
              curve: Motion.move,
              child: layered
                  ? RaisedSurface(
                      radius: 13,
                      fill: glass && !dark
                          ? [Colors.white.withValues(alpha: .96), Colors.white.withValues(alpha: .96)]
                          : null,
                    )
                  : DecoratedBox(decoration: fill),
            ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final MapEntry(key: value, value: label) in widget.segments.entries)
                Semantics(
                  key: _segments.putIfAbsent(value, GlobalKey.new),
                  button: true,
                  enabled: enabled,
                  selected: value == selected,
                  child: _tooltip(
                    widget.tooltips[value],
                    _Pressable(
                      onTap: onChanged == null ? null : () => onChanged(value),
                      builder: (context, hovered, focused) => Container(
                        padding: const EdgeInsets.symmetric(horizontal: Space.md),
                        alignment: Alignment.center,
                        decoration: (value == selected && thumb == null && !layered ? fill : const BoxDecoration())
                            .copyWith(
                              borderRadius: BorderRadius.circular(Radii.pill),
                              border: _ring(context, focused, 0),
                            ),
                        child: Text(
                          label,
                          // One weight for every segment: a bolder selection would widen it and shift the others.
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w500,
                            color: !enabled
                                ? palette.textMuted
                                : value == selected || hovered
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

Widget _tooltip(String? message, Widget child) =>
    message == null ? child : Tooltip(message: message, waitDuration: const Duration(milliseconds: 400), child: child);

/// A square tile whose icon lights up while on; the tooltip names it.
class AppIconToggle extends StatelessWidget {
  const AppIconToggle({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.value,
    required this.onChanged,
    this.alert = false,
    this.size = 40,
  });

  final Widget icon;
  final String tooltip;
  final bool value, alert;
  final double size;
  final ValueChanged<bool>? onChanged;

  static const _grey = ColorFilter.matrix([
    .2126, .7152, .0722, 0, 0, //
    .2126, .7152, .0722, 0, 0,
    .2126, .7152, .0722, 0, 0,
    0, 0, 0, 1, 0,
  ]);
  static const _color = ColorFilter.matrix([
    1, 0, 0, 0, 0, //
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0,
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = StyleTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    final enabled = onChanged != null;
    final radius = tokens.glassRadius(Radii.control);
    final glyph = value && tokens.layered
        ? IconTheme.merge(data: IconThemeData(color: scheme.primary), child: icon)
        : icon;
    final content = Stack(
      alignment: Alignment.center,
      children: [
        AnimatedOpacity(
          duration: Motion.of(context, Motion.quick),
          opacity: value ? 1 : (enabled ? .4 : .2),
          child: ColorFiltered(colorFilter: value ? _color : _grey, child: glyph),
        ),
        if (alert)
          Positioned(
            top: tokens.glass ? 6 : 4,
            right: tokens.glass ? 6 : 4,
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: scheme.error, shape: BoxShape.circle),
            ),
          ),
      ],
    );
    return _tooltip(
      tooltip,
      Semantics(
        label: tooltip,
        toggled: value,
        enabled: enabled,
        child: _Pressable(
          radius: radius,
          onTap: enabled ? () => onChanged!(!value) : null,
          builder: (context, hovered, focused) {
            if (!tokens.layered) {
              return AnimatedContainer(
                duration: Motion.of(context, Motion.quick),
                width: size,
                height: size,
                decoration: BoxDecoration(
                  color: value ? scheme.surfaceContainerHighest : scheme.surface,
                  borderRadius: BorderRadius.circular(Radii.control),
                  border: focused
                      ? Border.all(color: scheme.primary, width: 2)
                      : Border.all(color: hovered ? scheme.outline : scheme.outlineVariant),
                ),
                child: content,
              );
            }
            final baseFill = tokens.raisedFill.first;
            final activeFill = tokens.glass
                ? Color.lerp(baseFill, scheme.primary.withValues(alpha: baseFill.a), dark ? .38 : .22)!
                : Color.alphaBlend(scheme.primary.withValues(alpha: dark ? .22 : .11), baseFill);
            final ring = value && !tokens.glass
                ? List.filled(2, scheme.primary.withValues(alpha: dark ? .55 : .42))
                : null;
            return Container(
              foregroundDecoration: focused
                  ? BoxDecoration(
                      borderRadius: BorderRadius.circular(radius),
                      border: Border.all(color: scheme.primary, width: 2),
                    )
                  : null,
              child: TweenAnimationBuilder<Color?>(
                duration: Motion.of(context, Motion.quick),
                tween: ColorTween(end: value ? activeFill : baseFill),
                builder: (context, color, child) => RaisedSurface(
                  width: size,
                  height: size,
                  radius: Radii.control,
                  lift: hovered && enabled ? .8 : .45,
                  fill: color == null ? null : List.filled(2, color),
                  ring: ring,
                  child: child,
                ),
                child: content,
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A pill that switches on tap: tinted with a check while on, outlined with [icon] while off.
class AppToggleChip extends StatelessWidget {
  const AppToggleChip({super.key, required this.label, required this.value, required this.onChanged, this.icon});

  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final enabled = onChanged != null;
    final fill = Color.alphaBlend(
      scheme.primary.withValues(alpha: theme.brightness == Brightness.dark ? .2 : .1),
      scheme.surface,
    );
    final ink = readableColor(palette.controlPrimary, fill, 4.5);
    final glyph = value ? AppIcons.check_rounded : icon;
    return Semantics(
      button: true,
      toggled: value,
      enabled: enabled,
      label: label,
      excludeSemantics: true,
      child: Opacity(
        opacity: enabled ? 1 : .45,
        child: _Pressable(
          onTap: enabled ? () => onChanged!(!value) : null,
          builder: (context, hovered, focused) => AnimatedContainer(
            duration: Motion.of(context, Motion.quick),
            height: 30,
            padding: EdgeInsets.only(left: glyph == null ? Space.md : 10, right: Space.md),
            decoration: BoxDecoration(
              color: value
                  ? fill
                  : hovered
                  ? scheme.onSurface.withValues(alpha: .04)
                  : scheme.surface.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(Radii.pill),
              border: focused
                  ? Border.all(color: scheme.primary, width: 2)
                  : Border.all(
                      color: value
                          ? scheme.primary.withValues(alpha: .45)
                          : hovered
                          ? scheme.outline
                          : scheme.outlineVariant,
                    ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (glyph != null) ...[
                  Icon(glyph, size: 14, color: value ? ink : scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: value ? ink : scheme.onSurfaceVariant,
                    ),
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

/// A label with a switch on the right, or a checkbox on the left; the whole row toggles.
class AppToggleRow extends StatelessWidget {
  const AppToggleRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.checkbox = false,
  });

  final String title;
  final String? subtitle;
  final bool value, checkbox;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: onChanged == null ? TextStyle(color: BrandPalette.of(context).textMuted) : null),
        if (subtitle != null)
          Text(subtitle!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ],
    );
    return MergeSemantics(
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: onChanged == null ? null : () => onChanged!(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: Space.xs),
          child: Row(
            children: checkbox
                ? [
                    AppCheckbox(value: value, onChanged: onChanged),
                    const SizedBox(width: Space.md),
                    Expanded(child: text),
                  ]
                : [
                    Expanded(child: text),
                    const SizedBox(width: Space.md),
                    AppSwitch(value: value, onChanged: onChanged),
                  ],
          ),
        ),
      ),
    );
  }
}

/// A compact pill for an immediate action, using the shared chip theme.
class AppActionChip extends StatelessWidget {
  const AppActionChip({super.key, required this.label, required this.onPressed, this.tooltip});

  final String label;
  final VoidCallback? onPressed;
  final String? tooltip;

  @override
  Widget build(BuildContext context) =>
      ActionChip(label: Text(label), tooltip: tooltip, onPressed: onPressed, visualDensity: VisualDensity.compact);
}

/// The raised body behind a compact toolbar button or group; the clear style leaves [child] bare.
class RaisedControl extends StatelessWidget {
  const RaisedControl({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => !StyleTokens.of(context).layered
      ? child
      : Stack(
          children: [
            const Positioned.fill(child: RaisedSurface(radius: Radii.control, lift: .45)),
            Material(type: MaterialType.transparency, child: child),
          ],
        );
}
