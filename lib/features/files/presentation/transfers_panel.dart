import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/menu.dart';
import '../../../design/privacy.dart';
import '../../../design/theme.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/result.dart';
import '../../../l10n/app_localizations.dart';
import '../../connections/api.dart';
import '../application/edits.dart';
import '../application/file_ops.dart';
import '../application/file_preview.dart';
import '../application/file_systems.dart' show localFiles;
import '../application/open_with.dart';
import '../application/transfers.dart';
import '../domain/open_with.dart';
import '../domain/transfer.dart';
import 'file_preview.dart';
import 'file_text.dart';
import 'open_local.dart';
import 'open_with_dialog.dart';
import 'text_editor.dart';

/// Asks through dialogs in [context], the window's; registered once so queued work can ask from any page.
class DialogTransferUi implements TransferUi {
  DialogTransferUi(this.context);
  final BuildContext context;

  @override
  ConnectPrompts get prompts => DialogPrompts(context);

  @override
  Future<ConflictAnswer?> conflict(Transfer transfer, Conflict conflict, CancellationToken cancel) async {
    if (!context.mounted) return null;
    final navigator = Navigator.of(context);
    final route = DialogRoute<ConflictAnswer>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: Theme.of(context).brightness == Brightness.dark ? .5 : .28),
      builder: (_) => _ConflictDialog(transfer, conflict),
    );
    // Only this dialog closes; a password prompt opened above it meanwhile stays.
    cancel.whenCancelled.then((_) {
      if (route.isActive) navigator.removeRoute(route);
    }).ignore();
    return navigator.push(route);
  }
}

class _ConflictDialog extends StatefulWidget {
  const _ConflictDialog(this.transfer, this.conflict);
  final Transfer transfer;
  final Conflict conflict;

  @override
  State<_ConflictDialog> createState() => _ConflictDialogState();
}

class _ConflictDialogState extends State<_ConflictDialog> {
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final c = widget.conflict;
    final name = c.existing.name;
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    Widget side(String label, String where, FileEntry e) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelMedium),
          Text(where, style: muted, maxLines: 1, overflow: TextOverflow.ellipsis),
          Text([formatSize(e.size), formatTime(e.modified)].where((s) => s.isNotEmpty).join(' · '), style: muted),
        ],
      ),
    );
    String label(ConflictChoice choice) => switch (choice) {
      ConflictChoice.replace => l.replace,
      ConflictChoice.merge => l.merge,
      ConflictChoice.keepBoth => l.keepBoth,
      ConflictChoice.skip => l.skip,
      ConflictChoice.cancel => l.cancel,
    };
    final t = widget.transfer;
    return AppDialog(
      width: 508,
      title: Text(switch (c.kind) {
        ConflictKind.file => l.conflictFile(name),
        ConflictKind.directory => l.conflictDir(name),
        ConflictKind.fileOnDir => l.conflictType(name),
      }),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PrivacyRevealText(
              c.path,
              selectable: true,
              style: mono(context, theme.textTheme.bodySmall),
              eyeButtonKey: const ValueKey('transfer-conflict-reveal'),
            ),
            const SizedBox(height: Space.md),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                side(
                  l.existingItem,
                  t.target.local ? l.thisComputer : PrivacyScope.mask(context, t.target.label),
                  c.existing,
                ),
                const SizedBox(width: Space.lg),
                side(
                  l.incomingItem,
                  t.source.local ? l.thisComputer : PrivacyScope.mask(context, t.source.label),
                  c.incoming,
                ),
              ],
            ),
            const SizedBox(height: Space.sm),
            AppToggleRow(checkbox: true, value: _all, onChanged: (v) => setState(() => _all = v), title: l.applyToAll),
          ],
        ),
      ),
      actions: [
        for (final choice in c.choices)
          choice == c.choices.first
              ? FilledButton(
                  autofocus: true,
                  onPressed: () => Navigator.pop(context, ConflictAnswer(choice, all: _all)),
                  child: Text(label(choice)),
                )
              : TextButton(
                  onPressed: () =>
                      Navigator.pop(context, ConflictAnswer(choice, all: _all && choice != ConflictChoice.cancel)),
                  child: Text(label(choice)),
                ),
      ],
    );
  }
}

/// Edits first (they hold the user's unsaved work), then transfers, newest first. An edit with nothing left to
/// upload reads as finished, though its copy is still watched until cleared.
class TransfersPanel extends ConsumerWidget {
  const TransfersPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final transfers = ref.watch(transfersProvider).reversed.toList();
    final edits = ref.watch(editsProvider);
    final moving = ref.watch(editProgressProvider).values.toList();
    final manager = ref.read(transfersProvider.notifier);
    EditProgress? progressOf(ExternalEdit e) =>
        moving.where((p) => p.host == e.host && p.remotePath == e.remotePath).firstOrNull;
    final opening = [
      for (final p in moving)
        if (!edits.any((e) => e.host == p.host && e.remotePath == p.remotePath)) p,
    ];
    final settled = [
      for (final e in edits)
        if (e.state == EditState.clean && progressOf(e) == null) e.id,
    ];
    void clear() {
      manager.clearFinished();
      for (final id in settled) {
        ref.read(editsProvider.notifier).finish(id);
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton.icon(
              onPressed: transfers.any((t) => !t.state.active) || settled.isNotEmpty ? clear : null,
              icon: Icon(AppIcons.clear_all, size: 16),
              label: Text(l.clearFinished),
            ),
          ],
        ),
        const SizedBox(height: Space.sm),
        if (transfers.isEmpty && edits.isEmpty && opening.isEmpty)
          BrandHint(pose: BrandPose.sftpTransfer, label: l.none, size: 88),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final p in opening) _EditProgressRow(p),
              for (final e in edits) _EditRow(e, progressOf(e)),
              if ((edits.isNotEmpty || opening.isNotEmpty) && transfers.isNotEmpty) const Divider(height: Space.xl),
              for (final t in transfers) TransferRow(t),
            ],
          ),
        ),
      ],
    );
  }
}

class TransferRow extends ConsumerWidget {
  const TransferRow(this.t, {super.key});
  final Transfer t;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final manager = ref.read(transfersProvider.notifier);
    String place(FileEnd end) => end.local ? l.thisComputer : end.label;
    final name = TransferManager.endStyle(t.source).name(t.source.path);
    final total = t.total;
    final fraction = total == null || total == 0 ? null : (t.bytes / total).clamp(0.0, 1.0);
    final status = switch (t.state) {
      TransferState.queued => l.tsQueued,
      TransferState.waiting => l.tsWaiting,
      TransferState.pausing => l.tsPausing,
      TransferState.paused => l.tsPaused,
      TransferState.running => switch (t.phase) {
        TransferPhase.scanning => l.tsScanning,
        TransferPhase.verifying => l.tsVerifying,
        TransferPhase.publishing => l.tsPublishing,
        _ =>
          [formatSize(t.bytes), if (total != null) formatSize(total)].join(' / ') +
              (t.speed > 0 ? '  ${formatSize(t.speed.round())}/s' : ''),
      },
      TransferState.completed => l.tsCompleted,
      TransferState.cancelled => l.tsCancelled,
      TransferState.interrupted => l.tsInterrupted,
      TransferState.failed =>
        t.error == 'connect'
            ? l.errConnect(t.detail)
            : t.error == 'leftoverPart'
            ? l.leftoverPart(t.detail)
            : fileErrorCode(l, t.error ?? ''),
    };
    final extra = [
      if ((t.totalFiles ?? 0) > 1) l.filesCount(t.files, t.totalFiles!),
      if (t.skipped > 0) l.skippedCount(t.skipped),
    ].join(' · ');
    final result = t.localResult;
    final resultName = result == null ? '' : localFiles.style.name(result);
    // A downloaded program must not run from a double click here; text scripts only ever open for editing.
    final open = result == null || (opensByRunning(resultName) && !isCommonTextFile(resultName))
        ? null
        : () => openLocalFile(context, ref, result);
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.md),
      child: Row(
        children: [
          Icon(
            t.upload ? AppIcons.upload : (t.download ? AppIcons.download : AppIcons.swap_horiz),
            size: 16,
            color: t.state == TransferState.failed ? scheme.error : scheme.primary,
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTap: open,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Tooltip(
                    message: PrivacyScope.mask(context, '${t.source.path}\n→ ${t.target.path}'),
                    child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  PrivacyText(
                    '${place(t.source)} → ${place(t.target)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: muted,
                  ),
                  if (t.state == TransferState.running || t.state == TransferState.paused)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: Space.xs),
                      child: LinearProgressIndicator(
                        value: t.phase == TransferPhase.scanning ? null : fraction,
                        minHeight: 3,
                      ),
                    ),
                  Text(
                    [status, if (extra.isNotEmpty) extra].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.state == TransferState.failed ? muted?.copyWith(color: scheme.error) : muted,
                  ),
                ],
              ),
            ),
          ),
          if (t.state == TransferState.running && t.phase == TransferPhase.copying && !t.directory && !t.sessionOnly)
            IconButton(
              tooltip: l.pause,
              onPressed: () => manager.pause(t.id),
              icon: Icon(AppIcons.pause_outlined, size: 16),
            ),
          if (t.state == TransferState.paused ||
              (t.state == TransferState.interrupted && t.checkpoint?.settled == true))
            IconButton(
              tooltip: l.resume,
              onPressed: () => manager.resume(t.id),
              icon: Icon(AppIcons.play_arrow, size: 16),
            ),
          if (t.state.active && t.state != TransferState.paused)
            IconButton(
              tooltip: l.cancel,
              onPressed: () => manager.cancel(t.id),
              icon: Icon(AppIcons.close, size: 16),
            )
          else ...[
            if (t.state.canRetry && !t.sessionOnly)
              IconButton(
                tooltip: l.retry,
                onPressed: () => manager.retry(t.id),
                icon: Icon(AppIcons.refresh, size: 16),
              ),
            IconButton(
              tooltip: l.remove,
              onPressed: () => manager.remove(t.id),
              icon: Icon(AppIcons.delete_outline, size: 16),
            ),
          ],
        ],
      ),
    );
  }
}

/// A file being downloaded to open in an editor, before its edit exists.
class _EditProgressRow extends StatelessWidget {
  const _EditProgressRow(this.p);
  final EditProgress p;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.md),
      child: Row(
        children: [
          Icon(AppIcons.download, size: 16, color: theme.colorScheme.primary),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: p.remotePath,
                  child: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                _EditBar(p),
                Text('${p.hostLabel} · ${_bytes(p)}', maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _bytes(EditProgress p) => [formatSize(p.bytes), if (p.total != null) formatSize(p.total)].join(' / ');

class _EditBar extends StatelessWidget {
  const _EditBar(this.p);
  final EditProgress p;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: Space.xs),
    child: LinearProgressIndicator(value: p.fraction, minHeight: 3),
  );
}

class _EditRow extends ConsumerWidget {
  const _EditRow(this.e, this.progress);
  final ExternalEdit e;
  final EditProgress? progress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final edits = ref.read(editsProvider.notifier);
    final canChoose = ref.read(editorLauncherProvider).canChoose;

    Future<void> finish() async {
      if (e.unsaved) {
        final ok = await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            content: Text(l.discardEdit(e.name)),
            actions: [
              TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.discard),
              ),
            ],
          ),
        );
        if (!(ok ?? false)) return;
      }
      await edits.finish(e.id);
    }

    void report(AppError error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(fileErrorCode(l, error.code))));
      }
    }

    Future<void> reopen([OpenWithApp? app]) async {
      final preferred = app ?? ref.read(editorAppsProvider).defaultForFile(e.name);
      if (preferred.isBuiltIn && isPreviewableImageFile(e.name)) {
        if (revealImagePreview(e.localPath)) return;
        try {
          final bytes = await readImagePreviewBytes(localFiles, e.localPath);
          if (context.mounted) await showImagePreview(context, id: e.localPath, name: e.name, bytes: bytes);
        } on Object catch (error) {
          if (app == null && error is OpFailure && notPreviewableImage.contains(error.code)) {
            if (!await edits.reopen(e.id)) report(const AppError('launchFailed'));
          } else if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(fileError(l, error))));
          }
        }
      } else if (preferred.isBuiltIn) {
        final id = (e.host, e.remotePath);
        if (revealTextEditor(id)) return;
        final result = await edits.reopenText(e.id, (text, save, pending) async {
          if (context.mounted) {
            await showTextEditor(context, id: id, name: e.name, text: text, save: save, remote: true, pending: pending);
          }
        });
        if (result case Err(:final error)) {
          if (error.code != 'ansiText') return report(error);
          try {
            if (context.mounted) await previewLocalText(context, e.localPath);
          } on Object {
            report(error);
          }
        }
      } else if (!await edits.reopen(e.id, app: app)) {
        report(const AppError('launchFailed'));
      }
    }

    Future<void> openWith() async {
      final apps = ref.read(editorAppsProvider.notifier);
      final choice = await showOpenWithDialog(context, e.name);
      if (choice == null) return;
      if (choice.remember) {
        final saved = await apps.setDefault(e.name, choice.app);
        if (saved case Err(:final error)) report(error);
      }
      if (context.mounted) await reopen(choice.app);
    }

    final status = switch (e.state) {
      EditState.clean => l.esClean,
      EditState.modified => l.esModified,
      EditState.uploading => l.esUploading,
      EditState.conflict => l.editConflict,
      EditState.failed =>
        e.error == 'cleanupFailed'
            ? l.editCleanupFailed(localFiles.style.parent(e.localPath))
            : fileErrorCode(l, e.error ?? ''),
    };
    final warn = e.state == EditState.conflict || e.state == EditState.failed;
    final progress = this.progress;
    // Nothing left to upload: the edit reads as a finished transfer; a later save brings the full row back.
    final settled = e.state == EditState.clean && progress == null;
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                settled ? AppIcons.download_done : AppIcons.edit_note,
                size: settled ? 16 : 18,
                color: warn ? scheme.error : scheme.primary,
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: reopen,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Tooltip(
                        message: e.remotePath,
                        child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                      if (progress != null) _EditBar(progress),
                      Text(
                        '${e.hostLabel} · ${progress == null ? status : _bytes(progress)}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: warn ? muted?.copyWith(color: scheme.error) : muted,
                      ),
                    ],
                  ),
                ),
              ),
              if (e.state == EditState.modified || e.state == EditState.failed)
                IconButton(
                  tooltip: l.upload,
                  onPressed: () => edits.upload(e.id),
                  icon: Icon(AppIcons.upload, size: 16),
                ),
              IconButton(tooltip: l.open, onPressed: () => reopen(), icon: Icon(AppIcons.open_in_new, size: 16)),
              AppMenuButton<VoidCallback>(
                tooltip: l.more,
                icon: Icon(AppIcons.more_horiz, size: 16),
                onSelected: (run) => run(),
                items: () => [
                  if (canChoose || isCommonTextFile(e.name)) AppMenuItem(value: openWith, label: l.openWith),
                  AppMenuItem(value: () => edits.redownload(e.id), label: l.redownload),
                  if (!settled) AppMenuItem(value: finish, label: l.finishEdit),
                ],
              ),
              if (settled)
                IconButton(
                  tooltip: l.remove,
                  onPressed: () => edits.finish(e.id),
                  icon: Icon(AppIcons.delete_outline, size: 16),
                ),
            ],
          ),
          if (!settled)
            Padding(
              padding: const EdgeInsets.only(left: 32),
              child: AppToggleRow(
                checkbox: true,
                title: l.autoUpload,
                value: e.autoUpload,
                onChanged: (on) => edits.setAutoUpload(e.id, on),
              ),
            ),
          if (e.state == EditState.conflict)
            Padding(
              padding: const EdgeInsets.only(left: 32),
              child: Wrap(
                spacing: Space.sm,
                children: [
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: scheme.error),
                    onPressed: () => edits.upload(e.id, force: true),
                    child: Text(l.overwrite),
                  ),
                  TextButton(onPressed: () => edits.upload(e.id, asCopy: true), child: Text(l.uploadAsCopy)),
                  TextButton(onPressed: () => edits.redownload(e.id), child: Text(l.redownload)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
