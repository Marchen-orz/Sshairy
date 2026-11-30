import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/dialog.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../adapters/backup_file.dart';
import '../application/backup.dart';
import '../application/sync_local.dart';
import '../application/sync_service.dart';
import '../domain/sync_content.dart';
import 'sync_categories.dart';
import 'sync_settings.dart';

class BackupSettings extends ConsumerStatefulWidget {
  const BackupSettings({super.key});

  @override
  ConsumerState<BackupSettings> createState() => _BackupSettingsState();
}

class _BackupSettingsState extends ConsumerState<BackupSettings> {
  var _busy = false;
  String? _result;
  var _failed = false;

  Future<void> _run(Future<void> Function(BackupService) action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _result = null;
      _failed = false;
    });
    try {
      await action(ref.read(backupProvider));
    } on Object catch (error) {
      if (!mounted) return;
      final l = AppLocalizations.of(context);
      setState(() {
        _failed = true;
        _result = switch (error) {
          SyncError() => syncErrorText(l, error),
          BackupWriteFailure(:final completed, :final pending) => [
            if (completed.isNotEmpty) l.backupCompleted(completed.map((c) => syncCategoryName(l, c)).join(' · ')),
            if (pending.isNotEmpty) l.backupIncomplete(pending.map((c) => syncCategoryName(l, c)).join(' · ')),
            if (completed.isEmpty && pending.isEmpty) l.errSave,
          ].join('\n'),
          _ => l.backupFileError,
        };
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export(BackupService backup) async {
    final l = AppLocalizations.of(context);
    var initial = SyncCategory.ordinary;
    Set<SyncCategory>? selected;
    while (true) {
      if (!mounted) return;
      selected = await chooseSyncCategories(context, title: l.backupExport, action: l.syncContinue, initial: initial);
      if (selected == null || !mounted) return;
      final missing = await backup.missingDependencies(selected);
      if (!mounted) return;
      if (missing.isEmpty) break;
      final proceed = await showAppDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          title: Text(l.backupDependencies),
          content: Text(l.backupDependenciesHint(missing.map((c) => syncCategoryName(l, c)).join(' · '))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.backupChangeSelection)),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.syncContinue)),
          ],
        ),
      );
      if (proceed == null) return;
      if (proceed) break;
      initial = selected;
    }
    if (!mounted) return;
    final categories = selected;
    final path = await pickBackupDestination();
    if (path == null || !mounted) return;
    final done = await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => BackupPassphraseDialog(
        title: l.backupSetPassphrase,
        repeat: true,
        submit: (passphrase) async {
          try {
            await backup.exportTo(path, categories, passphrase);
          } on BackupAlreadyExists {
            throw const SyncError(SyncFailure.backupExists);
          }
        },
      ),
    );
    if (done == true && mounted) setState(() => _result = l.backupExported);
  }

  Future<void> _import(BackupService backup) async {
    final path = await pickBackup();
    if (path == null || !mounted) return;
    final l = AppLocalizations.of(context);
    BackupArchive? archive;
    final unlocked = await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => BackupPassphraseDialog(
        title: l.backupUnlock,
        repeat: false,
        submit: (passphrase) async => archive = await backup.open(path, passphrase),
      ),
    );
    final source = archive;
    if (unlocked != true || source == null || !mounted) return;
    final counts = source.counts;
    final note = source.unknown == 0 ? null : l.backupUnsupported(source.unknown);
    var initial = counts.keys.toSet().difference({SyncCategory.credentials, SyncCategory.knownHosts});
    while (true) {
      if (!mounted) return;
      final categories = await chooseSyncCategories(
        context,
        title: l.backupImport,
        action: l.backupPreview,
        initial: initial,
        available: counts.keys,
        counts: counts,
        note: note,
      );
      if (categories == null || !mounted) return;
      initial = categories;
      var plan = await backup.preview(source, categories);
      if (!mounted) return;
      if (plan.conflicts.isNotEmpty) {
        final choices = await showAppDialog<Map<String, SyncSide>>(
          context: context,
          builder: (_) => SyncConflictDialog(plan.conflicts, ref.read(syncLocalProvider), backup: true),
        );
        if (choices == null) return;
        plan = await backup.preview(source, categories, choices: choices, previous: plan);
        if (!mounted) return;
      }
      final auto = ref.read(syncProvider).config;
      final confirm = await showAppDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          title: Text(l.backupPreview),
          content: ListView(
            shrinkWrap: true,
            children: [
              Text(l.backupPlanCounts(plan.newItems, plan.same, plan.conflicts.length)),
              for (final e in plan.skipped.entries) Text(l.backupSkipped(syncCategoryName(l, e.key), e.value)),
              if (auto.autoSync && SyncCategory.sectionsOf(categories).intersection(auto.selection).isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: Space.sm),
                  child: Text(l.backupWillSync),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.backupChangeSelection)),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.backupImport)),
          ],
        ),
      );
      if (confirm == null || !mounted) return;
      if (!confirm) continue;
      await backup.apply(plan);
      if (mounted) setState(() => _result = l.backupImported);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: Space.sm,
          runSpacing: Space.sm,
          children: [
            OutlinedButton(onPressed: _busy ? null : () => _run(_export), child: Text(l.backupExport)),
            OutlinedButton(onPressed: _busy ? null : () => _run(_import), child: Text(l.backupImport)),
          ],
        ),
        if (_result case final text?) ...[
          const SizedBox(height: Space.sm),
          Text(text, style: _failed ? TextStyle(color: Theme.of(context).colorScheme.error) : null),
        ],
      ],
    );
  }
}
