import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/double_click.dart';
import '../../../design/dialog.dart';
import '../../../design/menu.dart';
import '../../../design/popup.dart';
import '../../../design/privacy.dart';
import '../../../design/scrolling.dart';
import '../../../design/text_prompt.dart';
import '../../../design/theme.dart';
import '../../../foundation/file_system.dart';
import '../../../foundation/result.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../../../platform/file_drag_out.dart';
import '../../../platform/file_drop.dart';
import '../../connections/api.dart';
import '../../hosts/api.dart';
import '../../settings/api.dart';
import '../adapters/desktop.dart';
import '../application/bookmarks.dart';
import '../application/browser.dart';
import '../application/drag_out.dart';
import '../application/edits.dart';
import '../application/file_ops.dart';
import '../application/file_preview.dart';
import '../application/file_systems.dart';
import '../application/open_with.dart';
import '../application/text_editor.dart';
import '../application/transfers.dart';
import '../domain/open_with.dart';
import '../domain/transfer.dart';
import 'file_preview.dart';
import 'file_text.dart';
import 'open_local.dart';
import 'open_with_dialog.dart';
import 'text_editor.dart';

const _rowHeight = 28.0;

/// Entries picked in a pane, with the folder they were in: the pane may show another one before they are used.
class FileDrag {
  FileDrag(this.from, this.entries) : dir = from.path;
  final FileBrowser from;
  final List<FileEntry> entries;
  final String dir;

  List<String> get paths => [for (final e in entries) from.style.join(dir, e.name)];
}

/// Moves [drag] within its pane, or queues a copy into another one, after asking unless that is turned off.
/// The failure, if any.
Future<Object?> dropFiles(BuildContext context, WidgetRef ref, FileDrag drag, FileBrowser to, String targetDir) async {
  final move = drag.from == to, paths = drag.paths;
  final transfers = ref.read(transfersProvider.notifier);
  if (ref.read(settingsProvider).get(SettingKeys.confirmFileDrop)) {
    final settings = ref.read(settingsProvider.notifier);
    final l = AppLocalizations.of(context);
    final samePlace = drag.from.host?.id == to.host?.id && drag.from.location?.id == to.location?.id;
    String place(FileBrowser b, String path) {
      final shown = PrivacyScope.mask(context, path, maskAll: b.local);
      final name = b.host?.title ?? b.location?.label;
      return samePlace || name == null ? shown : '${PrivacyScope.mask(context, name)}:$shown';
    }

    final from = place(drag.from, drag.dir), target = place(to, targetDir);
    final count = drag.entries.length, name = drag.entries.first.name;
    final text = switch ((move, count)) {
      (true, 1) => l.moveOneTo(name, from, target),
      (true, _) => l.moveManyTo(count, from, target),
      (false, 1) => l.copyOneTo(name, from, target),
      (false, _) => l.copyManyTo(count, from, target),
    };
    final dontAsk = await showAppDialog<bool>(context: context, builder: (_) => _DropDialog(text));
    if (dontAsk == null) return null;
    if (dontAsk) unawaited(settings.set(SettingKeys.confirmFileDrop, false));
  }
  return move
      ? to.moveTo(drag.entries, targetDir, from: drag.dir)
      : queueCopy(transfers, drag.from, paths, to, targetDir);
}

/// Pops whether to stop asking, or null when cancelled.
class _DropDialog extends StatefulWidget {
  const _DropDialog(this.text);

  final String text;

  @override
  State<_DropDialog> createState() => _DropDialogState();
}

class _DropDialogState extends State<_DropDialog> {
  var _dontAsk = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return AppDialog(
      content: SingleChildScrollView(child: Text(widget.text)),
      leadingAction: InkWell(
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: () => setState(() => _dontAsk = !_dontAsk),
        child: Padding(
          padding: const EdgeInsets.only(right: Space.xs),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                value: _dontAsk,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                onChanged: (value) => setState(() => _dontAsk = value ?? false),
              ),
              const SizedBox(width: Space.xs),
              Text(l.dontShowAgain, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        TextButton(autofocus: true, onPressed: () => Navigator.pop(context, _dontAsk), child: Text(l.confirm)),
      ],
    );
  }
}

/// One directory listing with its toolbar (docs/MODULES.md §4). The two-pane page and the terminal's side panel
/// both use it; with [panes] set, items can be sent or dragged to another pane, otherwise downloads ask for a folder.
class FilePane extends ConsumerStatefulWidget {
  const FilePane({
    super.key,
    required this.browser,
    this.panes = const [],
    this.pickHost = false,
    this.sidebar,
    this.syncAction,
    this.toolbarActions = const [],
  });

  final FileBrowser browser;

  /// Every pane on the page in order, this one included: items can be sent or dragged to the others.
  final List<FileBrowser> panes;

  /// Shows a host chooser in the toolbar, for the two-pane page.
  final bool pickHost;

  /// Left of the list, under the toolbar, once connected: the directory tree of the panel docked below.
  final Widget? sidebar;

  /// Opens folder sync, before the more menu, while the page has a single pane.
  final Widget? syncAction;

  /// Docking and close controls share the path toolbar instead of a separate panel header.
  final List<Widget> toolbarActions;

  @override
  ConsumerState<FilePane> createState() => _FilePaneState();
}

class _FilePaneState extends ConsumerState<FilePane> {
  final _list = FocusNode(debugLabel: 'file list');
  var _clicks = DoubleClick();
  String? _clicked;
  final _scroll = ScrollController();
  final _filter = TextEditingController();
  final _pathField = TextEditingController();
  var _editingPath = false, _dropping = false, _nativeDragging = false;
  final _localEditors = <String>{};
  final _previewing = <Object>{};
  var _editedPath = '';
  var _typed = '';
  Timer? _typedReset;

  /// Column widths being dragged or saved, over the stored ones.
  Map<DoubleSetting, double>? _columnDraft;

  FileBrowser get b => widget.browser;
  AppLocalizations get l => AppLocalizations.of(context);
  TransferManager get _transfers => ref.read(transfersProvider.notifier);
  FileDragOut get _dragOut => ref.read(fileDragOutProvider);

  @override
  void initState() {
    super.initState();
    b.setShowHidden(ref.read(settingsProvider).get(SettingKeys.showHidden));
    b.addListener(_browserChanged);
  }

  @override
  void didUpdateWidget(FilePane old) {
    super.didUpdateWidget(old);
    if (old.browser != b) {
      old.browser.removeListener(_browserChanged);
      b.addListener(_browserChanged);
      b.setShowHidden(ref.read(settingsProvider).get(SettingKeys.showHidden));
    }
  }

  /// Any move, from this pane, the tree or the terminal, closes the path field and the filter the browser dropped.
  void _browserChanged() {
    if (_editingPath && b.path != _editedPath) setState(() => _editingPath = false);
    if (_filter.text != b.filter) _filter.text = b.filter;
  }

  @override
  void dispose() {
    b.removeListener(_browserChanged);
    _typedReset?.cancel();
    _list.dispose();
    _scroll.dispose();
    _filter.dispose();
    _pathField.dispose();
    super.dispose();
  }

  void _toast(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _report(Object? failure) {
    if (failure != null) _toast(fileError(l, failure));
  }

  /// With [source], Markdown opens for editing instead of rendered.
  Future<void> _open(FileEntry e, {bool source = false}) async {
    if (e.browsable) return b.enter(e);
    if (e.kind != FileKind.file || b.location != null) return;
    final path = b.pathOf(e);
    final host = b.host;
    final preferred = ref.read(editorAppsProvider).defaultForFile(e.name);
    final fs = b.fs;
    final id = host == null ? path : (host.id, path);
    if (isPreviewableImageFile(e.name) && preferred.isBuiltIn) {
      if ((e.size ?? 0) > maxImagePreviewBytes) {
        await _openPath(e.name, path, host, fs, app: const OpenWithApp.system());
      } else if (fs != null) {
        await _openImagePreview(
          e.name,
          path,
          fs,
          id,
          fallbackToSystem: () => _openPath(e.name, path, host, fs, app: const OpenWithApp.system()),
        );
      }
      return;
    }
    if (fs != null && isCommonTextFile(e.name) && (e.size ?? 0) > maxTextEditorBytes && preferred.isBuiltIn) {
      await _openLargePreview(e.name, path, host, fs, id);
      return;
    }
    await _openPath(e.name, path, host, fs, source: source);
  }

  Future<void> _preview(FileEntry e) async {
    if (e.browsable || e.kind != FileKind.file || b.location != null) return;
    final path = b.pathOf(e);
    final host = b.host;
    final fs = b.fs;
    final id = host == null ? path : (host.id, path);
    if (isPreviewableImageFile(e.name)) {
      if (fs != null) await _openImagePreview(e.name, path, fs, id);
      return;
    }
    if ((e.size ?? 0) > maxTextEditorBytes) {
      if (fs != null) await _openLargePreview(e.name, path, host, fs, id);
      return;
    }
    if (host != null) {
      if (revealTextEditor(id)) return;
      final edits = ref.read(editsProvider.notifier);
      final result = await edits.openText(host, path, (text, save, pending) async {
        if (mounted) {
          await showTextEditor(
            context,
            id: id,
            name: e.name,
            text: text,
            save: save,
            remote: true,
            pending: pending,
            preview: true,
          );
        }
      });
      if (result case Err(:final error)) {
        if (const {'textTooLarge', 'ansiText'}.contains(error.code) && fs != null) {
          await _openLargePreview(e.name, path, host, fs, id);
        } else if (mounted) {
          _toast(fileErrorCode(l, error.code));
        }
      }
      return;
    }
    if (revealTextEditor(path) || !_localEditors.add(path)) return;
    try {
      final document = await TextFileDocument.open(localFiles, path);
      if (mounted) {
        await showTextEditor(
          context,
          id: path,
          name: e.name,
          text: document.text,
          preview: true,
          save: (text) async {
            await document.save(text);
            return null;
          },
        );
      }
    } on OpFailure catch (error) {
      if (const {'textTooLarge', 'ansiText'}.contains(error.code) && fs != null) {
        await _openLargePreview(e.name, path, host, fs, id);
      } else if (mounted) {
        _report(error);
      }
    } on Object catch (error) {
      if (mounted) _report(error);
    } finally {
      _localEditors.remove(path);
    }
  }

  Future<void> _openImagePreview(
    String name,
    String path,
    FileSystem fs,
    Object id, {
    Future<void> Function()? fallbackToSystem,
  }) async {
    if (revealImagePreview(id) || !_previewing.add(('image', id))) return;
    try {
      final bytes = await readImagePreviewBytes(fs, path);
      if (mounted) await showImagePreview(context, id: id, name: name, bytes: bytes);
    } on OpFailure catch (error) {
      if (notPreviewableImage.contains(error.code) && fallbackToSystem != null) {
        await fallbackToSystem();
      } else if (mounted) {
        _report(error);
      }
    } on Object catch (error) {
      if (mounted) _report(error);
    } finally {
      _previewing.remove(('image', id));
    }
  }

  Future<void> _openLargePreview(String name, String path, Host? host, FileSystem fs, Object id) async {
    if (revealLargeTextPreview(id) || !_previewing.add(('text', id))) return;
    final fileSystems = ref.read(fileSystemsProvider);
    try {
      final initial = await readTextPreviewSlice(fs, path);
      if (mounted) {
        await showLargeTextPreview(
          context,
          id: id,
          name: name,
          initial: initial,
          loadSlice: (slice) async {
            if (host == null) return readTextPreviewSlice(localFiles, path, slice: slice);
            fileSystems.remember(host);
            final handle = await fileSystems.acquire(host.id, const NoPrompts());
            try {
              return await readTextPreviewSlice(handle.fs, path, slice: slice);
            } finally {
              handle.release();
            }
          },
        );
      }
    } on Object catch (error) {
      if (mounted) _report(error);
    } finally {
      _previewing.remove(('text', id));
    }
  }

  Future<void> _openWith(FileEntry e) async {
    final host = b.host;
    final path = b.pathOf(e);
    // The pane may be on another host by the time a program is picked.
    final fs = b.fs;
    final choice = await showOpenWithDialog(context, e.name);
    if (choice == null || !mounted) return;
    if (choice.remember) {
      final saved = await ref.read(editorAppsProvider.notifier).setDefault(e.name, choice.app);
      if (!mounted) return;
      if (saved case Err(:final error)) _toast(fileErrorCode(l, error.code));
    }
    await _openPath(e.name, path, host, fs, app: choice.app);
  }

  Future<void> _openPath(
    String name,
    String path,
    Host? host,
    FileSystem? fs, {
    OpenWithApp? app,
    bool source = false,
  }) async {
    if (host == null) return openLocalFile(context, ref, path, app: app, source: source);
    final preferred = app ?? ref.read(editorAppsProvider).defaultForFile(name);
    final id = (host.id, path);
    if (preferred.isBuiltIn && isPreviewableImageFile(name)) {
      if (fs != null) {
        await _openImagePreview(
          name,
          path,
          fs,
          id,
          fallbackToSystem: app == null ? () => _openPath(name, path, host, fs, app: const OpenWithApp.system()) : null,
        );
      }
      return;
    }
    final edits = ref.read(editsProvider.notifier);
    if (preferred.isBuiltIn && revealTextEditor(id)) return;
    final result = preferred.isBuiltIn
        ? await edits.openText(host, path, (text, save, pending) async {
            if (mounted) {
              await showTextEditor(
                context,
                id: id,
                name: name,
                text: text,
                save: save,
                remote: true,
                pending: pending,
                source: source,
              );
            }
          })
        : await edits.open(host, path, app: app);
    if (result case Err(:final error)) {
      if (error.code == 'ansiText' && fs != null) {
        await _openLargePreview(name, path, host, fs, id);
      } else if (mounted) {
        _toast(fileErrorCode(l, error.code));
      }
    }
  }

  Future<void> _saveColumns(Map<DoubleSetting, double> widths) async {
    setState(() => _columnDraft = widths);
    try {
      await ref.read(settingsProvider.notifier).patch({for (final e in widths.entries) e.key.key: e.value});
    } on Object catch (error) {
      if (mounted) _report(error);
    } finally {
      if (mounted && identical(_columnDraft, widths)) setState(() => _columnDraft = null);
    }
  }

  List<FileEntry> _targets(FileEntry? clicked) {
    final sel = b.selection;
    if (clicked == null || sel.any((e) => e.name == clicked.name)) return sel;
    return [clicked];
  }

  List<FileBrowser> get _others => [
    for (final pane in widget.panes)
      if (pane != b) pane,
  ];

  /// What a pane shows; the column number tells apart panes on the same target.
  String _paneName(FileBrowser pane) {
    String name(FileBrowser p) => p.host?.title ?? p.location?.label ?? l.thisComputer;
    final title = name(pane);
    final shared = widget.panes.where((p) => p.ready && name(p) == title).length > 1;
    return shared ? '$title (${widget.panes.indexOf(pane) + 1})' : title;
  }

  void _send(FileDrag items, FileBrowser to) => _report(queueCopy(_transfers, b, items.paths, to, to.path));

  bool _canDropToFolder(FileDrag drag, String targetDir) {
    if (!b.ready || drag.entries.isEmpty || targetDir.isEmpty) return false;
    if (drag.from == b) return canMoveEntriesTo(b, drag.entries, targetDir, from: drag.dir);
    return true;
  }

  Future<void> _drop(FileDrag drag, FileBrowser to, String targetDir) async {
    if (drag.entries.isEmpty || !to.ready) return;
    final failure = await dropFiles(context, ref, drag, to, targetDir);
    if (mounted) _report(failure);
  }

  void _maybeStartNativeDragOut(Offset globalPosition, FileDrag drag) {
    if (_nativeDragging || !b.ready || drag.entries.isEmpty) return;
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    if (globalPosition.dx >= 0 &&
        globalPosition.dy >= 0 &&
        globalPosition.dx <= size.width &&
        globalPosition.dy <= size.height) {
      return;
    }
    unawaited(_startNativeDragOut(drag));
  }

  Future<void> _startNativeDragOut(FileDrag drag) async {
    if (_nativeDragging || !mounted) return;
    _nativeDragging = true;
    try {
      final FileDragOutResult result;
      if (b.local) {
        result = await _dragOut.startLocal(drag.paths);
      } else {
        final fileSystems = ref.read(fileSystemsProvider);
        final FsHandle handle;
        if (b.location != null) {
          handle = await b.location!.acquire();
        } else {
          final host = b.host;
          if (host == null) return;
          fileSystems.remember(host);
          handle = await fileSystems.acquire(host.id, const NoPrompts());
        }
        final CollectedDragOut collected;
        try {
          collected = await collectDragOutItems(handle.fs, drag.dir, drag.entries);
        } on Object {
          handle.release();
          rethrow;
        }
        if (collected.items.isEmpty) {
          handle.release();
          return;
        }
        final source = FsDragOutSource(handle, collected.remotePaths);
        result = await _dragOut.startVirtual(collected.items, source);
      }
      if (result.outcome == FileDragOutOutcome.internal && result.clientPhysicalPosition != null && mounted) {
        _dropInternal(drag, result.clientPhysicalPosition!);
      }
    } on Object catch (error) {
      if (mounted) _report(error);
    } finally {
      _nativeDragging = false;
    }
  }

  void _dropInternal(FileDrag drag, Offset physicalClientPosition) {
    final view = View.of(context);
    final logical = physicalClientPosition / view.devicePixelRatio;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hit, logical, view.viewId);
    for (final entry in hit.path) {
      final target = entry.target;
      if (target is _RenderFilePaneDropSurface) {
        if (target.browser != b) unawaited(_drop(drag, target.browser, target.browser.path));
        return;
      }
    }
  }

  Future<void> _downloadTo(FileDrag picked) async {
    final dir = await pickDirectory();
    if (dir == null || picked.entries.isEmpty) return;
    _report(queueCopy(_transfers, b, picked.paths, null, dir));
  }

  Future<void> _uploadPicked() async {
    _upload(await pickFiles());
  }

  void _upload(List<String> localPaths) {
    if (localPaths.isEmpty || !b.ready) return;
    _report(queueCopy(_transfers, null, localPaths, b, b.path));
  }

  Future<void> _newFolder() async {
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(title: l.newFolder),
    );
    if (name != null && name.trim().isNotEmpty) _report(await b.mkdir(name));
  }

  Future<void> _rename(FileEntry e, String dir) async {
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(title: l.rename, initial: e.name),
    );
    if (name != null && name.trim().isNotEmpty) _report(await b.rename(e, name, from: dir));
  }

  Future<void> _delete(FileDrag picked) async {
    final items = picked.entries;
    if (items.isEmpty) return;
    String text;
    if (items.length > 1) {
      text = l.deleteMany(items.length);
    } else if (items.single.isDir) {
      final count = await countTree(b.fs!, picked.paths.single, items.single).catchError((_) => 1);
      text = count > 1 ? l.deleteTree(items.single.name, count - 1) : l.deleteOne(items.single.name);
    } else {
      text = l.deleteOne(items.single.name);
    }
    if (!mounted) return;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        content: Text(text),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );
    if (ok ?? false) _report(await b.delete(items, from: picked.dir));
  }

  Future<void> _chmod(FileEntry e, String dir) async {
    final mode = await showAppDialog<int>(context: context, builder: (_) => _ModeDialog(e.name, e.mode ?? 0));
    if (mode != null) _report(await b.chmod(e, mode, from: dir));
  }

  /// Whether the preview shows [e] as something other than plain text to edit.
  bool _hasPreview(FileEntry e) {
    final size = e.size ?? 0;
    if (isPreviewableImageFile(e.name)) return size <= maxImagePreviewBytes;
    return size > maxTextEditorBytes || isMarkdownFile(e.name) && size <= maxMarkdownPreviewBytes;
  }

  Future<void> _menu(Offset at, FileEntry? clicked) async {
    if (clicked != null && !b.selected.contains(clicked.name)) b.select(clicked.name);
    final items = _targets(clicked);
    final picked = FileDrag(b, items);
    final others = _others;
    final fs = b.fs;
    AppMenuItem<VoidCallback> item(String label, IconData icon, VoidCallback? run) =>
        AppMenuItem(value: run ?? () {}, label: label, icon: icon, enabled: run != null);
    final single = items.length == 1 ? items.single : null;
    final file = single != null && single.kind == FileKind.file && b.location == null;
    final preview = file && _hasPreview(single);
    final builtIn = file && ref.read(editorAppsProvider).defaultForFile(single.name).isBuiltIn;
    final markdown = preview && isMarkdownFile(single.name) && (single.size ?? 0) <= maxMarkdownPreviewBytes;
    final edit = b.host != null || builtIn && markdown;
    final run = await showAppMenu<VoidCallback>(
      context: context,
      anchor: anchorAt(at),
      items: [
        if (single != null) ...[
          if (!preview || !builtIn || markdown)
            item(
              single.browsable || !edit ? l.open : l.editFile,
              single.browsable ? AppIcons.folder_open_outlined : AppIcons.edit_outlined,
              single.browsable || file ? () => _open(single, source: edit) : null,
            ),
          if (file) ...[
            if (preview) item(l.previewFile, AppIcons.visibility_outlined, () => _preview(single)),
            item(l.openWith, AppIcons.open_in_new, () => _openWith(single)),
          ],
        ],
        if (items.isNotEmpty) ...[
          if (others.length == 1)
            item(l.sendToOther, AppIcons.swap_horiz, others.single.ready ? () => _send(picked, others.single) : null)
          else if (others.isNotEmpty) ...[
            for (final to in others.where((o) => o.ready))
              item(l.sendTo(_paneName(to)), AppIcons.swap_horiz, () => _send(picked, to)),
            if (!others.any((o) => o.ready)) item(l.sendToOther, AppIcons.swap_horiz, null),
          ] else if (!b.local)
            item(l.downloadTo, AppIcons.download_outlined, () => _downloadTo(picked)),
          if (single != null) item(l.rename, AppIcons.drive_file_rename_outline, () => _rename(single, picked.dir)),
          if (single != null && fs != null && fs.canChmod && single.mode != null)
            item(l.permissions, AppIcons.lock_outline, () => _chmod(single, picked.dir)),
          item(
            l.copyPath,
            AppIcons.content_copy,
            () => Clipboard.setData(ClipboardData(text: items.map(b.pathOf).join('\n'))),
          ),
          item(l.delete, AppIcons.delete_outline, () => _delete(picked)),
          const AppMenuDivider(),
        ],
        item(l.newFolder, AppIcons.create_new_folder_outlined, _newFolder),
        if (!b.local) item(l.uploadFiles, AppIcons.upload_outlined, _uploadPicked),
        item(l.refresh, AppIcons.refresh, b.refresh),
      ],
    );
    run?.call();
  }

  void _tap(FileEntry e) {
    _list.requestFocus();
    final keys = HardwareKeyboard.instance;
    final modified = keys.isControlPressed || keys.isMetaPressed || keys.isShiftPressed;
    if (modified || _clicked != e.name) _clicks = DoubleClick();
    _clicked = e.name;
    b.select(e.name, toggle: keys.isControlPressed || keys.isMetaPressed, range: keys.isShiftPressed);
    if (!modified && _clicks.hit) {
      _clicks = DoubleClick();
      unawaited(_open(e));
    }
  }

  void _reveal(String name) {
    final i = b.visible.indexWhere((e) => e.name == name);
    if (i < 0 || !_scroll.hasClients) return;
    final top = i * _rowHeight, view = _scroll.position.viewportDimension;
    if (top < _scroll.offset) {
      _scroll.jumpTo(top);
    } else if (top + _rowHeight > _scroll.offset + view) {
      _scroll.jumpTo(top + _rowHeight - view);
    }
  }

  void _editPath() => setState(() {
    _pathField.text = _editedPath = b.path;
    _pathField.selection = TextSelection(baseOffset: 0, extentOffset: b.path.length);
    _editingPath = true;
  });

  void _move(int delta, {required bool extend}) {
    final names = b.visible.map((e) => e.name).toList();
    if (names.isEmpty) return;
    final current = b.selection.isEmpty
        ? -1
        : names.indexOf(delta > 0 ? b.selection.last.name : b.selection.first.name);
    final next = (current + delta).clamp(0, names.length - 1);
    b.select(names[next], range: extend);
    _reveal(names[next]);
  }

  /// The list's keys from MODULES §4; a focused text field or dialog gets its keys first.
  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final ctrl = keys.isControlPressed || keys.isMetaPressed;
    final sel = b.selection;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.enter when sel.length == 1:
        _open(sel.single);
      case LogicalKeyboardKey.space
          when event is KeyDownEvent &&
              _typed.isEmpty &&
              sel.length == 1 &&
              sel.single.kind == FileKind.file &&
              b.location == null &&
              !ctrl &&
              !keys.isAltPressed:
        unawaited(_preview(sel.single));
      case LogicalKeyboardKey.backspace:
        b.up();
      case LogicalKeyboardKey.f2 when sel.length == 1:
        _rename(sel.single, b.path);
      case LogicalKeyboardKey.f5:
        b.refresh();
      case LogicalKeyboardKey.delete when sel.isNotEmpty:
        _delete(FileDrag(b, sel));
      case LogicalKeyboardKey.keyA when ctrl:
        b.selectAll();
      case LogicalKeyboardKey.keyL when ctrl:
        _editPath();
      case LogicalKeyboardKey.arrowDown:
        _move(1, extend: keys.isShiftPressed);
      case LogicalKeyboardKey.arrowUp:
        _move(-1, extend: keys.isShiftPressed);
      case LogicalKeyboardKey.escape when sel.isNotEmpty:
        b.clearSelection();
      default:
        final ch = event.character;
        if (ctrl || keys.isAltPressed || ch == null || (ch.trim().isEmpty && _typed.isEmpty) || ch.codeUnitAt(0) < 32) {
          return KeyEventResult.ignored;
        }
        // Typing jumps to the first name that starts with what was typed in the last moment.
        _typed += ch.toLowerCase();
        _typedReset?.cancel();
        _typedReset = Timer(const Duration(milliseconds: 800), () => _typed = '');
        final hit = b.visible.where((e) => e.name.toLowerCase().startsWith(_typed)).firstOrNull;
        if (hit != null) {
          b.select(hit.name);
          _reveal(hit.name);
        }
    }
    return KeyEventResult.handled;
  }

  /// Whether a transfer that ended at [end] changed what this pane lists.
  bool _shows(FileEnd end) {
    if (!b.ready || end.host != b.host?.id || end.locationId != b.location?.id) return false;
    final sep = b.style.separator;
    return b.style.parent(end.path) == b.path || b.path == end.path || b.path.startsWith('${end.path}$sep');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    ref.listen(settingsProvider.select((s) => s.get(SettingKeys.showHidden)), (_, value) => b.setShowHidden(value));
    ref.listen(fileLocationsProvider, (_, _) => b.checkLocation());
    ref.listen(transfersProvider, (before, now) {
      final running = {
        for (final t in before ?? const <Transfer>[])
          if (t.state.active) t.id,
      };
      if (now.any((t) => running.contains(t.id) && !t.state.active && _shows(t.target))) b.refresh();
    });
    return ListenableBuilder(
      listenable: b,
      builder: (context, _) => FileDropZone(
        enabled: b.ready,
        onHover: (on) => setState(() => _dropping = on),
        onDrop: (paths, _) => _upload(paths),
        child: _FilePaneDropSurface(
          browser: b,
          child: DragTarget<FileDrag>(
          onWillAcceptWithDetails: (d) => d.data.from != b && b.ready,
          onAcceptWithDetails: (d) => _drop(d.data, b, b.path),
          builder: (context, candidates, _) => DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(
                color: _dropping || candidates.isNotEmpty ? scheme.primary : Colors.transparent,
                width: 2,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _toolbar(context),
                const Divider(),
                Expanded(
                  child: widget.sidebar == null || !b.ready
                      ? _body(context)
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(width: WorkspaceSize.directoryTree, child: widget.sidebar),
                            const VerticalDivider(width: WorkspaceSize.divider),
                            Expanded(child: _body(context)),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _toolbar(BuildContext context) {
    final theme = Theme.of(context);
    Widget icon(String tip, IconData i, VoidCallback? run) => IconButton(
      tooltip: tip,
      onPressed: run,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      style: IconButton.styleFrom(minimumSize: const Size(28, 28), padding: EdgeInsets.zero),
      icon: Icon(i, size: 16),
    );
    final layered = StyleTokens.of(context).layered;
    const actionGap = Space.xs / 2;
    // Keep the bevel behind the controls so narrow panes retain the full hit areas.
    Widget bevel(Widget child) => RaisedControl(child: child);
    List<Widget> group(List<Widget> buttons) =>
        layered ? [bevel(Row(mainAxisSize: MainAxisSize.min, children: buttons))] : buttons;
    final ready = b.ready;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = widget.toolbarActions.isNotEmpty && constraints.maxWidth < 560;
        // The host picker takes the room refresh had in a narrow column of the standalone page.
        final crowded = compact && widget.pickHost;
        final narrowDock = compact && constraints.maxWidth < WorkspaceSize.filePaneMinWidth;
        final filterWidth = compact ? 80.0 : 120.0;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: Space.xs),
          child: Row(
            children: [
              if (widget.pickHost) ...[
                ...group([_HostPicker(browser: b, maxWidth: compact ? (layered ? 76 : 96) : 160)]),
                if (layered) const SizedBox(width: Space.xs),
              ],
              ...group([
                if (!compact) ...[
                  icon(l.back, AppIcons.arrow_back, ready && b.canBack ? b.back : null),
                  icon(l.forward, AppIcons.arrow_forward, ready && b.canForward ? b.forward : null),
                ],
                icon(l.up, AppIcons.arrow_upward, ready ? b.up : null),
              ]),
              const SizedBox(width: Space.xs),
              Expanded(child: ready ? _path(theme) : const SizedBox.shrink()),
              const SizedBox(width: Space.xs),
              SizedBox(
                width: narrowDock ? filterWidth - Space.md : filterWidth,
                height: 28,
                child: TextField(
                  controller: _filter,
                  enabled: ready,
                  onChanged: b.setFilter,
                  style: theme.textTheme.bodySmall,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: l.filter,
                    prefixIcon: Icon(AppIcons.filter_list, size: 16),
                    prefixIconConstraints: const BoxConstraints(minWidth: 28),
                    contentPadding: const EdgeInsets.symmetric(vertical: Space.sm),
                  ),
                ),
              ),
              if (layered) const SizedBox(width: Space.xs),
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: actionGap,
                children: [
                  ...<Widget>[
                    if (!crowded) icon(l.refresh, AppIcons.refresh, ready ? b.refresh : null),
                    if (_bookmarkKey case final key?) _bookmarkMenu(key, ready),
                    ?widget.syncAction,
                    AppMenuButton<VoidCallback>(
                      tooltip: l.more,
                      enabled: ready,
                      icon: Icon(AppIcons.more_horiz, size: 16),
                      onSelected: (run) => run(),
                      items: () => [
                        if (compact) ...[
                          AppMenuItem(value: b.back, label: l.back, icon: AppIcons.arrow_back, enabled: b.canBack),
                          AppMenuItem(
                            value: b.forward,
                            label: l.forward,
                            icon: AppIcons.arrow_forward,
                            enabled: b.canForward,
                          ),
                          if (crowded) AppMenuItem(value: b.refresh, label: l.refresh, icon: AppIcons.refresh),
                          const AppMenuDivider(),
                        ],
                        AppMenuItem(value: _newFolder, label: l.newFolder),
                        if (!b.local) AppMenuItem(value: _uploadPicked, label: l.uploadFiles),
                        AppMenuItem(
                          checked: b.showHidden,
                          value: () => ref.read(settingsProvider.notifier).set(SettingKeys.showHidden, !b.showHidden),
                          label: l.hiddenFiles,
                        ),
                        AppMenuItem(
                          value: () => Clipboard.setData(ClipboardData(text: b.path)),
                          label: l.copyPath,
                        ),
                      ],
                    ),
                  ].map(bevel),
                  ...[
                    for (final action in widget.toolbarActions)
                      action is AppIconToggle || action is RaisedControl ? action : bevel(action),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  /// Bookmarks belong to a saved host or this computer; a phone's folders have no stable owner to keep them under.
  String? get _bookmarkKey => b.local ? Bookmarks.local : b.host?.id.value;

  Future<void> _addBookmark(String key, String path) async {
    final bookmarks = ref.read(bookmarksProvider.notifier);
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(title: l.addBookmark, hint: l.bookmarkAliasHint),
    );
    if (name == null || !mounted) return;
    try {
      final added = await bookmarks.add(key, path, alias: name);
      if (!added && mounted) _toast(l.errTooMany(Bookmarks.maxPerHost));
    } on Object catch (error) {
      if (mounted) _report(error);
    }
  }

  Future<void> _editBookmarkAlias(String key, String path) async {
    final bookmarks = ref.read(bookmarksProvider.notifier);
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: l.bookmarkAlias,
        initial: bookmarks.aliasOf(key, path) ?? '',
        hint: l.bookmarkAliasHint,
      ),
    );
    if (name == null) return;
    try {
      await bookmarks.setAlias(key, path, name);
    } on Object catch (error) {
      if (mounted) _report(error);
    }
  }

  Future<void> _toggleRemoveBookmark(String key, String path) async {
    try {
      await ref.read(bookmarksProvider.notifier).toggle(key, path);
    } on Object catch (error) {
      if (mounted) _report(error);
    }
  }

  Widget _bookmarkMenu(String key, bool ready) {
    final paths = ref.watch(bookmarksProvider)[key] ?? const [];
    final marked = paths.contains(b.path);
    return Builder(
      builder: (buttonContext) => IconButton(
        tooltip: l.bookmarks,
        icon: Icon(marked ? AppIcons.bookmark : AppIcons.bookmark_border, size: 16),
        onPressed: ready
            ? () {
                final currentPath = b.path;
                unawaited(
                  showAnchoredPopup<void>(
                    context: buttonContext,
                    anchor: anchorOf(buttonContext),
                    width: 288,
                    maxHeight: 440,
                    builder: (_) => _BookmarksPopover(
                      bookmarkKey: key,
                      currentPath: currentPath,
                      onSelect: (path) => unawaited(b.go(path)),
                      onAdd: () => unawaited(_addBookmark(key, currentPath)),
                      onRemove: () => unawaited(_toggleRemoveBookmark(key, currentPath)),
                      onEditAlias: () => unawaited(_editBookmarkAlias(key, currentPath)),
                      onMapLocal: (id) async {
                        try {
                          final folder = await pickDirectory();
                          if (folder != null && mounted) await ref.read(bookmarksProvider.notifier).mapLocal(id, folder);
                        } on Object catch (error) {
                          _report(error);
                        }
                      },
                      onError: _report,
                    ),
                  ),
                );
              }
            : null,
      ),
    );
  }

  /// Breadcrumbs; clicking the empty space after them or double clicking the current folder turns them into a path
  /// field. The click target lies under them rather than beside, so a long path keeps the whole width.
  Widget _path(ThemeData theme) {
    if (_editingPath) {
      return SizedBox(
        height: 28,
        child: TextField(
          controller: _pathField,
          autofocus: true,
          style: mono(context, theme.textTheme.bodySmall),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.sm),
          ),
          onTapOutside: (_) => setState(() => _editingPath = false),
          onSubmitted: (text) async {
            final error = await b.goTyped(text);
            if (!mounted) return;
            setState(() => _editingPath = error != null);
            _report(error);
          },
        ),
      );
    }
    final crumbs = b.style.crumbs(b.path);
    final trail = Stack(
      children: [
        Positioned.fill(
          child: Tooltip(
            message: l.editPath,
            waitDuration: const Duration(milliseconds: 600),
            child: InkWell(onTap: _editPath),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(
              children: [
                for (final (i, (label, path)) in crumbs.indexed) ...[
                  if (i > 0 && !(i == 1 && crumbs.first.$1 == '/'))
                    Icon(AppIcons.chevron_right, size: 14, color: theme.colorScheme.onSurfaceVariant),
                  () {
                    final crumb = InkWell(
                      borderRadius: BorderRadius.circular(Radii.control),
                      // The current folder has nowhere to go; double clicking it edits the path when no space is left.
                      onTap: i == crumbs.length - 1 ? null : () => b.go(path),
                      onDoubleTap: i == crumbs.length - 1 ? _editPath : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: Space.xs),
                        child: label.isEmpty
                            ? Icon(AppIcons.computer, size: 16, color: theme.colorScheme.onSurfaceVariant)
                            : b.local
                            ? PrivacyText(label, maskAll: true, style: theme.textTheme.bodySmall)
                            : Text(label, style: theme.textTheme.bodySmall),
                      ),
                    );
                    if (i == crumbs.length - 1 || path.isEmpty) return crumb;
                    return DragTarget<FileDrag>(
                      onWillAcceptWithDetails: (d) => _canDropToFolder(d.data, path),
                      onAcceptWithDetails: (d) => _drop(d.data, b, path),
                      builder: (context, candidates, _) => DecoratedBox(
                        decoration: BoxDecoration(
                          color: candidates.isNotEmpty ? theme.colorScheme.primary.withValues(alpha: .16) : null,
                          borderRadius: BorderRadius.circular(Radii.control),
                        ),
                        child: crumb,
                      ),
                    );
                  }(),
                ],
              ],
            ),
          ),
        ),
      ],
    );
    if (!StyleTokens.of(context).layered) return trail;
    return SunkenSurface(
      height: 28,
      radius: Radii.control,
      child: Material(type: MaterialType.transparency, child: trail),
    );
  }

  Widget _emptyListing(TextStyle? muted) {
    if (b.loading || b.listError != null) return const SizedBox.shrink();
    if (b.filter.isEmpty || !b.entries.any((entry) => b.showHidden || !entry.hidden)) {
      return Center(child: Text(l.emptyFolder, style: muted));
    }
    return Center(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.fileFilterNoMatches, style: muted, textAlign: TextAlign.center),
            TextButton(onPressed: () => b.setFilter(''), child: Text(l.clearFileFilter)),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    switch (b.status) {
      case BrowserStatus.idle when b.suspended:
        return const SizedBox.shrink();
      case BrowserStatus.idle when widget.pickHost:
        return _HostList(browser: b);
      case BrowserStatus.idle || BrowserStatus.connecting:
        return const Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)));
      case BrowserStatus.failed || BrowserStatus.lost:
        final text = b.status == BrowserStatus.lost ? l.errFsLost : connectErrorText(l, b.connectError);
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                text,
                style: TextStyle(color: theme.colorScheme.error),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Space.md),
              FilledButton.tonal(onPressed: () => b.reconnect(DialogPrompts(context)), child: Text(l.retry)),
            ],
          ),
        );
      case BrowserStatus.ready:
        break;
    }
    final items = b.visible;
    final host = b.host?.id;
    final opening = {
      for (final p in ref.watch(editProgressProvider).values)
        if (p.host == host && !p.upload) p.remotePath: p,
    };
    final settings = ref.watch(settingsProvider);
    return ScrollGutterLayout(
      builder: (context, box) {
        final width = box.maxWidth - ScrollGutterScope.gapOf(context);
        final columns = _Columns.fit(width, {
          for (final (column, shown) in [
            (SettingKeys.fileModifiedWidth, width >= 380),
            (SettingKeys.fileSizeWidth, width >= 300),
            (SettingKeys.fileModeWidth, width >= 560 && !b.local),
          ])
            if (shown) column: _columnDraft?[column] ?? settings.get(column),
        });
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (b.listError != null)
              Container(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.3),
                padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
                child: Text(
                  fileError(l, b.listError),
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                ),
              ),
            ScrollGutter(
              child: _Header(
                browser: b,
                columns: columns,
                onResize: (widths) => setState(() => _columnDraft = widths),
                onResized: _saveColumns,
              ),
            ),
            if (b.loading || b.refreshingQuietly)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            Expanded(
              child: Focus(
                focusNode: _list,
                onKeyEvent: _onKey,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _list.requestFocus();
                    b.clearSelection();
                  },
                  onSecondaryTapUp: (d) => _menu(d.globalPosition, null),
                  child: items.isEmpty
                      ? _emptyListing(muted)
                      : ListView.builder(
                          controller: _scroll,
                          itemExtent: _rowHeight,
                          itemCount: items.length,
                          itemBuilder: (context, i) {
                            final e = items[i];
                            final row = _Row(
                              entry: e,
                              columns: columns,
                              selected: b.selected.contains(e.name),
                              opening: opening[b.pathOf(e)],
                              onTap: () => _tap(e),
                              onSecondaryTap: (p) => _menu(p, e),
                            );
                            final canDragOut = _dragOut.supported;
                            if (!b.ready && _others.isEmpty && !canDragOut) return row;
                            final targets = _targets(e);
                            void onStart() {
                              if (!b.selected.contains(e.name)) b.select(e.name);
                            }

                            final Widget draggable = isMobilePlatform
                                ? LongPressDraggable<FileDrag>(
                                    data: FileDrag(b, targets),
                                    dragAnchorStrategy: pointerDragAnchorStrategy,
                                    onDragStarted: () {
                                      unawaited(HapticFeedback.selectionClick());
                                      onStart();
                                    },
                                    feedback: _DragFeedback(targets),
                                    child: row,
                                  )
                                : Draggable<FileDrag>(
                                    data: FileDrag(b, targets),
                                    dragAnchorStrategy: pointerDragAnchorStrategy,
                                    onDragStarted: onStart,
                                    onDragUpdate: canDragOut
                                        ? (details) =>
                                              _maybeStartNativeDragOut(details.globalPosition, FileDrag(b, targets))
                                        : null,
                                    feedback: _DragFeedback(targets),
                                    child: row,
                                  );
                            // Every row is a target, files refusing: a row changing type as a confirmed move removes
                            // it trips a debug check on the semantics tree.
                            final targetDir = b.pathOf(e);
                            return DragTarget<FileDrag>(
                              onWillAcceptWithDetails: (d) => e.browsable && _canDropToFolder(d.data, targetDir),
                              onAcceptWithDetails: (d) => _drop(d.data, b, targetDir),
                              builder: (context, candidates, _) {
                                final primary = Theme.of(context).colorScheme.primary;
                                return DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: candidates.isNotEmpty ? primary.withValues(alpha: .14) : null,
                                    border: candidates.isNotEmpty ? Border.all(color: primary) : null,
                                    borderRadius: BorderRadius.circular(Radii.control),
                                  ),
                                  child: draggable,
                                );
                              },
                            );
                          },
                        ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Marks a [FilePane] in the render tree so native drag-out returned inside the window routes to the right pane.
class _FilePaneDropSurface extends SingleChildRenderObjectWidget {
  const _FilePaneDropSurface({required this.browser, required super.child});

  final FileBrowser browser;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderFilePaneDropSurface(browser);

  @override
  void updateRenderObject(BuildContext context, _RenderFilePaneDropSurface renderObject) {
    renderObject.browser = browser;
  }
}

class _RenderFilePaneDropSurface extends RenderProxyBoxWithHitTestBehavior {
  _RenderFilePaneDropSurface(this.browser) : super(behavior: HitTestBehavior.translucent);

  FileBrowser browser;
}

/// Queues [paths] on [from] into [targetDir] on [to], either null for this device; the failure, if any.
Object? queueCopy(TransferManager transfers, FileBrowser? from, List<String> paths, FileBrowser? to, String targetDir) {
  try {
    transfers.enqueue(
      from: from?.host,
      paths: paths,
      to: to?.host,
      targetDir: targetDir,
      fromLocation: from?.placement,
      toLocation: to?.placement,
    );
    return null;
  } on OpFailure catch (e) {
    return e;
  }
}

class _Columns {
  const _Columns._(this.widths, this.name);

  /// Narrows the [widths] of the shown columns, last one first, until the name keeps its minimum in [width].
  factory _Columns.fit(double width, Map<DoubleSetting, double> widths) {
    final room = width - Space.md * 2 - 24 - (widths.containsKey(SettingKeys.fileModeWidth) ? Space.md : 0);
    var name = room - widths.values.fold(0.0, (sum, w) => sum + w);
    for (final column in widths.keys.toList().reversed) {
      final cut = math.min(WorkspaceSize.fileNameMin - name, widths[column]! - column.min);
      if (cut <= 0) continue;
      widths[column] = widths[column]! - cut;
      name += cut;
    }
    return _Columns._(widths, name);
  }

  /// The shown columns after the name, from left to right.
  final Map<DoubleSetting, double> widths;
  final double name;

  double? get modified => widths[SettingKeys.fileModifiedWidth];
  double? get size => widths[SettingKeys.fileSizeWidth];
  double? get mode => widths[SettingKeys.fileModeWidth];

  DoubleSetting? _before(DoubleSetting column) => widths.keys.takeWhile((c) => c != column).lastOrNull;

  /// The widths beside the left border of [column] once it moves by [delta]; every other border stays.
  Map<DoubleSetting, double> moved(DoubleSetting column, double delta) {
    final left = _before(column), width = widths[column]!;
    final leftWidth = left == null ? name : widths[left]!;
    final least = math.max((left?.min ?? WorkspaceSize.fileNameMin) - leftWidth, width - column.max);
    final most = math.min(width - column.min, (left?.max ?? double.infinity) - leftWidth);
    final by = delta.clamp(math.min(0.0, least), math.max(0.0, most));
    return {?left: leftWidth + by, column: width - by};
  }

  Map<DoubleSetting, double> reset(DoubleSetting column) => {
    for (final c in [?_before(column), column]) c: c.defaultValue,
  };
}

class _Header extends StatelessWidget {
  const _Header({required this.browser, required this.columns, required this.onResize, required this.onResized});

  final FileBrowser browser;
  final _Columns columns;

  /// Follows a drag; [onResized] takes the widths to keep.
  final ValueChanged<Map<DoubleSetting, double>> onResize, onResized;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final layered = StyleTokens.of(context).layered;
    Widget cell(String text, FileSort? sort, {TextAlign align = TextAlign.start}) {
      final active = sort != null && browser.sort == sort;
      final style = theme.textTheme.labelSmall?.copyWith(
        color: layered && active ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
      );
      final label = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(text, style: style, overflow: TextOverflow.ellipsis),
          ),
          if (active)
            Icon(browser.descending ? AppIcons.arrow_downward : AppIcons.arrow_upward, size: 12, color: style?.color),
        ],
      );
      if (sort == null) return label;
      final end = align == TextAlign.end;
      final button = InkWell(
        hoverColor: layered ? Colors.transparent : null,
        onTap: () => browser.setSort(sort),
        child: Align(
          alignment: end ? Alignment.centerRight : Alignment.centerLeft,
          child: label,
        ),
      );
      if (!layered) return button;
      // The label sits on the column edge: the hover surface reaches past it and stops short of the next column.
      return ListRowSurface(
        inset: end
            ? const EdgeInsets.fromLTRB(0, 1, -Space.sm, 1)
            : const EdgeInsets.fromLTRB(-Space.sm, 1, Space.sm, 1),
        child: button,
      );
    }

    final _Columns(:modified, :size, :mode) = columns;
    final sizeEdge = Space.md + (mode == null ? 0 : mode + Space.md) + (size ?? 0);
    // Each line stands in the gap before its column's label, measured from the right.
    final borders = [
      if (modified != null) (SettingKeys.fileModifiedWidth, l.colName, sizeEdge + modified + Space.sm),
      if (size != null) (SettingKeys.fileSizeWidth, modified == null ? l.colName : l.colModified, sizeEdge + Space.xs),
      if (mode != null) (SettingKeys.fileModeWidth, l.colSize, Space.md + mode + Space.xs),
    ];
    return SizedBox(
      height: 26,
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Row(
              children: [
                const SizedBox(width: 24),
                Expanded(child: cell(l.colName, FileSort.name)),
                if (modified != null) SizedBox(width: modified, child: cell(l.colModified, FileSort.modified)),
                if (size != null) SizedBox(width: size, child: cell(l.colSize, FileSort.size, align: TextAlign.end)),
                if (mode != null) ...[
                  const SizedBox(width: Space.md),
                  SizedBox(width: mode, child: cell('${l.permissions} · ${l.colOwner}', null)),
                ],
              ],
            ),
          ),
          if (!isMobilePlatform)
            for (final (column, label, right) in borders)
              Positioned(
                key: ValueKey('file-column-${column.key}'),
                top: 0,
                bottom: 0,
                right: right - WorkspaceSize.dividerGrab / 2,
                width: WorkspaceSize.dividerGrab,
                child: _ColumnBorder(
                  label: label,
                  column: column,
                  columns: columns,
                  onResize: onResize,
                  onResized: onResized,
                ),
              ),
        ],
      ),
    );
  }
}

/// The draggable left border of [column].
class _ColumnBorder extends StatefulWidget {
  const _ColumnBorder({
    required this.label,
    required this.column,
    required this.columns,
    required this.onResize,
    required this.onResized,
  });

  final String label;
  final DoubleSetting column;
  final _Columns columns;
  final ValueChanged<Map<DoubleSetting, double>> onResize, onResized;

  @override
  State<_ColumnBorder> createState() => _ColumnBorderState();
}

class _ColumnBorderState extends State<_ColumnBorder> {
  /// The columns when the drag began, and how far the pointer has gone since.
  _Columns? _from;
  var _moved = 0.0;

  void _step(double delta) => widget.onResized(widget.columns.moved(widget.column, delta));

  void _finish() {
    final from = _from;
    if (from == null) return;
    setState(() => _from = null);
    widget.onResized(from.moved(widget.column, _moved));
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final delta = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => -Space.sm,
      LogicalKeyboardKey.arrowRight => Space.sm,
      _ => null,
    };
    if (delta == null) return KeyEventResult.ignored;
    _step(delta);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: widget.label,
      onIncrease: () => _step(Space.sm),
      onDecrease: () => _step(-Space.sm),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        child: Focus(
          onKeyEvent: _onKey,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: () => widget.onResized(widget.columns.reset(widget.column)),
            onHorizontalDragStart: (_) => setState(() {
              _from = widget.columns;
              _moved = 0;
            }),
            onHorizontalDragUpdate: (details) {
              final from = _from;
              if (from == null) return;
              _moved += details.delta.dx;
              widget.onResize(from.moved(widget.column, _moved));
            },
            onHorizontalDragEnd: (_) => _finish(),
            onHorizontalDragCancel: _finish,
            child: Center(
              child: Builder(
                builder: (context) => ColoredBox(
                  color: _from != null || Focus.of(context).hasFocus ? scheme.primary : scheme.outlineVariant,
                  child: const SizedBox(width: WorkspaceSize.divider, height: Space.md),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.entry,
    required this.columns,
    required this.selected,
    this.opening,
    required this.onTap,
    required this.onSecondaryTap,
  });

  final FileEntry entry;
  final _Columns columns;
  final bool selected;

  /// The download that will open this file in an editor.
  final EditProgress? opening;
  final VoidCallback onTap;
  final void Function(Offset) onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final e = entry;
    final icon = switch (e.kind) {
      FileKind.directory => AppIcons.folder,
      FileKind.link when e.linkToDir => AppIcons.folder_open,
      FileKind.link => AppIcons.link,
      FileKind.file => AppIcons.description_outlined,
      FileKind.other => AppIcons.insert_drive_file_outlined,
    };
    return ListRowSurface(
      selected: selected,
      inset: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: 1),
      child: InkWell(
        hoverColor: StyleTokens.of(context).layered ? Colors.transparent : null,
        onTap: onTap,
        onSecondaryTapUp: (d) => onSecondaryTap(d.globalPosition),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.md),
              child: Row(
                children: [
                  Icon(icon, size: 16, color: e.browsable ? scheme.primary : scheme.onSurfaceVariant),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Text(
                      e.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: e.hidden ? theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant) : null,
                    ),
                  ),
                  if (columns.modified case final width?)
                    SizedBox(
                      width: width,
                      child: Text(
                        formatTime(e.modified),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                  if (columns.size case final width?)
                    SizedBox(
                      width: width,
                      child: Text(
                        e.isDir ? '' : formatSize(e.size),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                        textAlign: TextAlign.end,
                      ),
                    ),
                  if (columns.mode case final width?) ...[
                    const SizedBox(width: Space.md),
                    SizedBox(
                      width: width,
                      child: Text(
                        [formatMode(e.mode), ?e.owner].join(' '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono(context, muted),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (opening != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LinearProgressIndicator(value: opening!.fraction, minHeight: 2),
              ),
          ],
        ),
      ),
    );
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback(this.entries);
  final List<FileEntry> entries;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(Radii.control),
      color: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(entries.length == 1 && entries.single.isDir ? AppIcons.folder : AppIcons.description_outlined, size: 16),
            const SizedBox(width: Space.sm),
            Text(entries.length == 1 ? entries.single.name : '${entries.first.name} +${entries.length - 1}'),
          ],
        ),
      ),
    );
  }
}

IconData _placeIcon(FileLocation place) =>
    place.kind == FileLocationKind.computer ? AppIcons.computer : AppIcons.smartphone;

/// This computer, a linked device or a saved host, for the two-pane page.
class _HostPicker extends ConsumerWidget {
  const _HostPicker({required this.browser, required this.maxWidth});
  final FileBrowser browser;
  final double maxWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final hosts = sortHosts(ref.watch(hostsProvider), recent: true);
    final places = ref.watch(fileLocationsProvider);
    final current = browser.host;
    final location = browser.location;
    final mark = StyleTokens.of(context).layered && browser.ready;
    return AppMenuButton<Object?>(
      onSelected: (v) => v is FileLocation ? browser.openLocation(v) : browser.open(v as Host?, DialogPrompts(context)),
      items: () => [
        AppMenuItem(value: null, label: l.thisComputer, icon: AppIcons.computer, checked: mark ? browser.local : null),
        for (final p in places)
          AppMenuItem(
            value: p,
            label: PrivacyScope.mask(context, p.label),
            icon: _placeIcon(p),
            checked: mark ? p.id == location?.id : null,
          ),
        for (final h in hosts)
          AppMenuItem(
            value: h,
            label: PrivacyScope.mask(context, h.title),
            icon: AppIcons.dns_outlined,
            checked: mark ? h.id == current?.id : null,
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                location != null
                    ? _placeIcon(location)
                    : current == null && browser.fs != null
                    ? AppIcons.computer
                    : AppIcons.dns_outlined,
                size: 16,
              ),
              const SizedBox(width: Space.sm),
              Flexible(
                child: Text(
                  PrivacyScope.mask(
                    context,
                    location?.label ?? current?.title ?? (browser.fs != null ? l.thisComputer : '—'),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Icon(AppIcons.keyboard_arrow_down_rounded, size: 16),
            ],
          ),
        ),
      ),
    );
  }
}

/// What an unopened pane shows: the places it can open.
class _HostList extends ConsumerWidget {
  const _HostList({required this.browser});
  final FileBrowser browser;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final hosts = sortHosts(ref.watch(hostsProvider), recent: true);
    final muted = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
    return ListView(
      padding: const EdgeInsets.all(Space.md),
      children: [
        ListRowSurface.tile(
          ListTile(
            dense: true,
            leading: Icon(AppIcons.computer),
            title: Text(l.thisComputer),
            onTap: () => browser.open(null, DialogPrompts(context)),
          ),
        ),
        for (final p in ref.watch(fileLocationsProvider))
          ListRowSurface.tile(
            ListTile(
              dense: true,
              leading: Icon(_placeIcon(p)),
              title: PrivacyText(p.label, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => browser.openLocation(p),
            ),
          ),
        for (final h in hosts)
          ListRowSurface.tile(
            ListTile(
              dense: true,
              leading: Icon(AppIcons.dns_outlined),
              title: PrivacyText(h.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: PrivacyText(h.target, maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
              onTap: () => browser.open(h, DialogPrompts(context)),
            ),
          ),
      ],
    );
  }
}

class _ModeDialog extends StatefulWidget {
  const _ModeDialog(this.name, this.mode);
  final String name;
  final int mode;

  @override
  State<_ModeDialog> createState() => _ModeDialogState();
}

class _ModeDialogState extends State<_ModeDialog> {
  late int _mode = widget.mode & 0xFFF;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final monoStyle = mono(context, Theme.of(context).textTheme.bodyMedium);
    final rows = [(l.permOwner, 6), (l.permGroup, 3), (l.permOthers, 0)];
    final cols = [(l.permRead, 2), (l.permWrite, 1), (l.permExecute, 0)];
    return AppDialog(
      title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: [
              TableRow(
                children: [
                  const SizedBox.shrink(),
                  for (final (label, _) in cols)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                      child: Text(label, textAlign: TextAlign.center),
                    ),
                ],
              ),
              for (final (label, shift) in rows)
                TableRow(
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: Space.md),
                      child: Text(label),
                    ),
                    for (final (_, bit) in cols)
                      Padding(
                        padding: const EdgeInsets.all(Space.sm),
                        child: Center(
                          child: AppCheckbox(
                            value: _mode & (1 << (shift + bit)) != 0,
                            onChanged: (v) => setState(() => _mode ^= 1 << (shift + bit)),
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: Space.md),
          Text('${(_mode & 0x1FF).toRadixString(8).padLeft(3, '0')}  ${formatMode(_mode)}', style: monoStyle),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, _mode), child: Text(l.save)),
      ],
    );
  }
}

class _BookmarkVerticalPointerState extends MultiDragPointerState {
  _BookmarkVerticalPointerState(super.initialPosition, super.kind, super.gestureSettings);

  static const _minMouseSlop = 6.0;

  @override
  void checkForResolutionAfterMove() {
    assert(pendingDelta != null);
    final slop = math.max(_minMouseSlop, computeHitSlop(kind, gestureSettings));
    if (pendingDelta!.dy.abs() > slop) {
      resolve(GestureDisposition.accepted);
    }
  }

  @override
  void accepted(GestureMultiDragStartCallback starter) => starter(initialPosition);
}

class _BookmarkVerticalDragRecognizer extends MultiDragGestureRecognizer {
  _BookmarkVerticalDragRecognizer({super.debugOwner});

  @override
  MultiDragPointerState createNewPointerState(PointerDownEvent event) =>
      _BookmarkVerticalPointerState(event.position, event.kind, gestureSettings);

  @override
  String get debugDescription => 'bookmark vertical multidrag';
}

/// Starts a reorder drag on vertical mouse/trackpad movement (past a 6 px slop so clicks with minor jitter still
/// navigate) and requires a long press on touch so vertical swipes keep scrolling long bookmark lists.
class _BookmarkRowDragListener extends StatelessWidget {
  const _BookmarkRowDragListener({required this.index, required this.enabled, required this.child});

  final int index;
  final bool enabled;
  final Widget child;

  void _startDragging(BuildContext context, PointerDownEvent event) {
    final recognizer = event.kind == PointerDeviceKind.touch
        ? DelayedMultiDragGestureRecognizer(debugOwner: this)
        : _BookmarkVerticalDragRecognizer(debugOwner: this);
    recognizer.gestureSettings = MediaQuery.maybeGestureSettingsOf(context);
    SliverReorderableList.maybeOf(context)?.startItemDragReorder(index: index, event: event, recognizer: recognizer);
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: enabled ? (event) => _startDragging(context, event) : null,
    child: child,
  );
}

class _BookmarksPopover extends ConsumerWidget {
  const _BookmarksPopover({
    required this.bookmarkKey,
    required this.currentPath,
    required this.onSelect,
    required this.onAdd,
    required this.onRemove,
    required this.onEditAlias,
    required this.onMapLocal,
    required this.onError,
  });

  final String bookmarkKey;
  final String currentPath;
  final ValueChanged<String> onSelect;
  final VoidCallback onAdd;
  final VoidCallback onRemove;
  final VoidCallback onEditAlias;
  final Future<void> Function(String id) onMapLocal;
  final void Function(Object error) onError;

  Widget _actionRow(BuildContext context, {required IconData icon, required String label, required VoidCallback? onTap}) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : .4,
      child: PopupRow(
        onTap: onTap,
        child: Row(
          children: [
            SizedBox(
              width: 24,
              child: Icon(icon, size: 16, color: enabled ? scheme.onSurfaceVariant : BrandPalette.of(context).textMuted),
            ),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: enabled ? null : TextStyle(color: BrandPalette.of(context).textMuted),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final paths = ref.watch(bookmarksProvider)[bookmarkKey] ?? const [];
    final bookmarks = ref.read(bookmarksProvider.notifier);
    final marked = paths.contains(currentPath);
    final canReorder = paths.length > 1;
    final canToggle = marked || paths.length < Bookmarks.maxPerHost;
    final unmapped = [if (bookmarkKey == Bookmarks.local) ...bookmarks.unmappedLocal.entries];

    return PopupSurface(
      padding: const EdgeInsets.symmetric(vertical: Space.xs),
      child: PopupKeys(
        autofocus: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _actionRow(
              context,
              icon: marked ? AppIcons.bookmark_remove_outlined : AppIcons.bookmark_add_outlined,
              label: marked ? l.removeBookmark : l.addBookmark,
              onTap: canToggle
                  ? () {
                      Navigator.pop(context);
                      marked ? onRemove() : onAdd();
                    }
                  : null,
            ),
            if (marked)
              _actionRow(
                context,
                icon: AppIcons.drive_file_rename_outline,
                label: l.bookmarkAlias,
                onTap: () {
                  Navigator.pop(context);
                  onEditAlias();
                },
              ),
            if (paths.isNotEmpty || unmapped.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.xs),
                child: Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: .7)),
              ),
            if (paths.isNotEmpty || unmapped.isNotEmpty)
              Flexible(
                child: CustomScrollView(
                  primary: false,
                  shrinkWrap: true,
                  slivers: [
                    if (unmapped.isNotEmpty)
                      SliverList.builder(
                        itemCount: unmapped.length,
                        itemBuilder: (context, index) {
                          final entry = unmapped[index];
                          return PopupRow(
                            onTap: () {
                              Navigator.pop(context);
                              unawaited(onMapLocal(entry.key));
                            },
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 24,
                                  child: Icon(AppIcons.edit_outlined, size: 16, color: scheme.onSurfaceVariant),
                                ),
                                Expanded(
                                  child: Tooltip(
                                    message: l.syncLocalFolderUnavailable,
                                    excludeFromSemantics: true,
                                    child: Text(
                                      PrivacyScope.mask(context, entry.value.path),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    if (paths.isNotEmpty)
                      SliverReorderableList(
                        itemCount: paths.length,
                        proxyDecorator: (child, index, animation) =>
                            PopupSurface(radius: Radii.control, frosted: false, child: child),
                        onReorderItem: (from, to) {
                          unawaited(() async {
                            try {
                              await bookmarks.reorder(bookmarkKey, from, to);
                            } on Object catch (error) {
                              onError(error);
                            }
                          }());
                        },
                        itemBuilder: (context, index) {
                          final path = paths[index];
                          final alias = bookmarks.aliasOf(bookmarkKey, path);
                          final maskedPath = bookmarkKey == Bookmarks.local
                              ? PrivacyScope.mask(context, path, maskAll: true)
                              : PrivacyScope.mask(context, path);
                          final maskedAlias = alias == null || alias.isEmpty ? null : PrivacyScope.mask(context, alias);
                          return KeyedSubtree(
                            key: ValueKey(path),
                            child: PopupRow(
                              height: 34,
                              onTap: () {
                                Navigator.pop(context);
                                onSelect(path);
                              },
                              child: Row(
                                children: [
                                  Expanded(
                                    child: _BookmarkRowDragListener(
                                      index: index,
                                      enabled: canReorder,
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(minHeight: 34),
                                        child: Row(
                                          children: [
                                            SizedBox(
                                              width: 24,
                                              child: path == currentPath
                                                  ? Semantics(
                                                      selected: true,
                                                      child: Icon(AppIcons.check, size: 15, color: scheme.primary),
                                                    )
                                                  : null,
                                            ),
                                            Expanded(
                                              child: Tooltip(
                                                message: maskedAlias != null ? '$maskedAlias — $maskedPath' : maskedPath,
                                                excludeFromSemantics: true,
                                                child: Text(
                                                  maskedAlias ?? maskedPath,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  if (canReorder)
                                    GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () {},
                                      child: ReorderableDragStartListener(
                                        index: index,
                                        child: MouseRegion(
                                          cursor: SystemMouseCursors.grab,
                                          child: SizedBox(
                                            height: 34,
                                            child: Padding(
                                              padding: const EdgeInsets.only(left: Space.xs),
                                              child: Icon(
                                                AppIcons.drag_indicator,
                                                size: 15,
                                                color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
