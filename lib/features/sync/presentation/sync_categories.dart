import 'package:flutter/material.dart';

import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../domain/sync_content.dart';

String syncCategoryName(AppLocalizations l, SyncCategory category) => switch (category) {
  SyncCategory.hosts => l.syncCategoryHosts,
  SyncCategory.keys => l.syncCategoryKeys,
  SyncCategory.knownHosts => l.syncSectionKnownHosts,
  SyncCategory.local => l.syncCategoryLocal,
  SyncCategory.snippets => l.syncSectionSnippets,
  SyncCategory.forwards => l.syncSectionForwards,
  SyncCategory.bookmarks => l.syncCategoryRemoteBookmarks,
  SyncCategory.settings => l.syncSectionSettings,
  SyncCategory.ai => l.syncCategoryAiTranslation,
  SyncCategory.credentials => l.syncSectionCredentials,
};

Future<Set<SyncCategory>?> chooseSyncCategories(
  BuildContext context, {
  required String title,
  required String action,
  required Set<SyncCategory> initial,
  Iterable<SyncCategory> available = SyncCategory.values,
  Map<SyncCategory, int> counts = const {},
  String? note,
  bool allowEmpty = false,
}) {
  final selected = initial.intersection(available.toSet());
  final l = AppLocalizations.of(context);
  return showAppDialog<Set<SyncCategory>>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AppDialog(
        width: 460,
        title: Text(title),
        content: ListView(
          shrinkWrap: true,
          children: [
            for (final c in available)
              AppToggleRow(
                title: counts.containsKey(c) ? '${syncCategoryName(l, c)} · ${counts[c]}' : syncCategoryName(l, c),
                subtitle: c == SyncCategory.credentials ? l.syncCredentialsHint : null,
                value: selected.contains(c),
                onChanged: (value) => setState(() => value ? selected.add(c) : selected.remove(c)),
              ),
            if (note != null)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: Text(note),
              ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
          FilledButton(
            onPressed: selected.isEmpty && !allowEmpty ? null : () => Navigator.pop(context, selected),
            child: Text(action),
          ),
        ],
      ),
    ),
  );
}
