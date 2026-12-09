import 'package:flutter/material.dart';

import '../../../design/theme.dart';

typedef QuickBarEntry = ({String id, String label, String? shortcut, String? hint, bool enabled});

/// A single flat desktop row for saved terminal actions.
class QuickBarStrip extends StatelessWidget {
  const QuickBarStrip({
    super.key,
    required this.items,
    required this.onSend,
    required this.onManage,
    required this.emptyLabel,
    required this.manageLabel,
  });

  final List<QuickBarEntry> items;
  final ValueChanged<String> onSend;
  final VoidCallback onManage;
  final String emptyLabel;
  final String manageLabel;

  static const height = 28.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final border = theme.colorScheme.outlineVariant.withValues(alpha: .5);
    return SizedBox(
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLowest,
          border: Border(
            top: BorderSide(color: border, width: WorkspaceSize.divider),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: items.isEmpty
                  ? Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const ValueKey('quick-bar-empty'),
                        onPressed: onManage,
                        style: _buttonStyle(theme),
                        icon: const Icon(Icons.add_rounded, size: 15),
                        label: Text(emptyLabel, maxLines: 1),
                      ),
                    )
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final item in items) ...[
                            if (item != items.first)
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 2),
                                child: SizedBox(height: 14, child: VerticalDivider(width: 1, color: border)),
                              ),
                            Tooltip(
                              message:
                                  item.hint ??
                                  (item.shortcut == null ? item.label : '${item.label} · ${item.shortcut}'),
                              waitDuration: const Duration(milliseconds: 500),
                              child: TextButton(
                                onPressed: item.enabled ? () => onSend(item.id) : null,
                                style: _buttonStyle(theme),
                                child: Text(item.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
            ),
            const SizedBox(width: 2),
            IconButton(
              key: const ValueKey('quick-bar-manage'),
              tooltip: manageLabel,
              onPressed: onManage,
              style: IconButton.styleFrom(
                minimumSize: const Size.square(height),
                fixedSize: const Size.square(height),
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                shape: const RoundedRectangleBorder(),
              ),
              icon: const Icon(Icons.tune_rounded, size: 15),
            ),
          ],
        ),
      ),
    );
  }

  static ButtonStyle _buttonStyle(ThemeData theme) => TextButton.styleFrom(
    minimumSize: const Size(0, height),
    maximumSize: const Size(double.infinity, height),
    padding: const EdgeInsets.symmetric(horizontal: 8),
    visualDensity: VisualDensity.standard,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: const RoundedRectangleBorder(),
    foregroundColor: theme.colorScheme.onSurfaceVariant,
    textStyle: theme.textTheme.labelMedium,
  );
}
