import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import 'theme.dart';

extension InterfaceStyleName on InterfaceStyle {
  String label(AppLocalizations l) => switch (this) {
    InterfaceStyle.clear => l.styleNameClear,
    InterfaceStyle.cumulus => l.styleNameCumulus,
  };
}

/// A miniature of the shell drawn in [style] with the current palette: a sidebar with its selected item,
/// a search field, a host card and a primary button.
class StylePreview extends StatelessWidget {
  const StylePreview(this.style, {super.key, this.height = 56});

  final InterfaceStyle style;
  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final p = BrandPalette.fromTheme(theme);
    final tokens = StyleTokens.build(style, p);
    Widget bar(Color color, double width, [double h = 3]) => Container(
      width: width,
      height: h,
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(h / 2)),
    );
    final layered = style.layered;
    return Theme(
      data: theme.copyWith(extensions: [...theme.extensions.values.where((e) => e is! StyleTokens), tokens]),
      child: Container(
        height: height,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: tokens.canvas,
          borderRadius: BorderRadius.circular(Radii.control - 2),
          border: Border.all(color: p.borderSubtle),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 22,
              color: p.sidebar,
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
              child: Column(
                children: [
                  if (layered)
                    RaisedSurface(
                      width: 14,
                      height: 12,
                      radius: 4,
                      alignment: Alignment.center,
                      child: bar(p.controlPrimary, 6, 2),
                    )
                  else
                    Container(
                      width: 14,
                      height: 12,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: p.navigationSelection, borderRadius: BorderRadius.circular(4)),
                      child: bar(p.onNavigationSelection, 6, 2),
                    ),
                  const SizedBox(height: 5),
                  bar(p.textSecondary, 8, 2),
                  const SizedBox(height: 5),
                  bar(p.textSecondary, 8, 2),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(child: SunkenSurface(height: 10, radius: 3, fill: layered ? null : p.surface)),
                        const SizedBox(width: 4),
                        if (layered)
                          RaisedSurface.accent(p.fillPrimary, width: 16, height: 10, radius: 3)
                        else
                          Container(
                            width: 16,
                            height: 10,
                            decoration: BoxDecoration(color: p.fillPrimary, borderRadius: BorderRadius.circular(3)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Expanded(
                      child: RaisedSurface(
                        radius: 4,
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        child: Row(
                          children: [
                            Container(
                              width: 9,
                              height: 9,
                              decoration: BoxDecoration(
                                color: p.primary.withValues(alpha: layered ? .22 : .14),
                                borderRadius: BorderRadius.circular(2.5),
                              ),
                            ),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [bar(p.text, 22), const SizedBox(height: 3), bar(p.textSecondary, 14)],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
