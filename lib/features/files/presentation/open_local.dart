import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/open_external.dart';
import '../../../l10n/app_localizations.dart';
import '../application/file_ops.dart';
import '../application/file_preview.dart';
import '../application/file_systems.dart' show localFiles;
import '../application/open_with.dart';
import '../application/text_editor.dart';
import '../domain/open_with.dart';
import 'file_preview.dart';
import 'file_text.dart';
import 'text_editor.dart';

final _opening = <String>{};

const _notForBuiltIn = {...notPreviewableImage, 'textTooLarge', 'notUtf8Text'};

/// Shows the text file at [path] on this computer read-only.
Future<void> previewLocalText(BuildContext context, String path) async {
  if (revealLargeTextPreview(path)) return;
  final initial = await readTextPreviewSlice(localFiles, path);
  if (!context.mounted) return;
  await showLargeTextPreview(
    context,
    id: path,
    name: localFiles.style.name(path),
    initial: initial,
    loadSlice: (slice) => readTextPreviewSlice(localFiles, path, slice: slice),
  );
}

/// Opens the file at [path] on this computer in [app], or in its type's default. A default that is built in hands
/// files it cannot show to the system. With [source], Markdown opens for editing instead of rendered.
Future<void> openLocalFile(
  BuildContext context,
  WidgetRef ref,
  String path, {
  OpenWithApp? app,
  bool source = false,
}) async {
  final l = AppLocalizations.of(context);
  final name = localFiles.style.name(path);
  final launcher = ref.read(editorLauncherProvider);
  final preferred = app ?? ref.read(editorAppsProvider).defaultForFile(name);
  void toast(String text) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  if (!preferred.isBuiltIn) {
    if (app == null && !isCommonTextFile(name)) {
      if (!await openFile(path)) toast(l.errLaunchFailed);
      return;
    }
    var opened = (await launcher.launch(preferred, path)).started;
    if (!opened && app == null && !preferred.isSystem) {
      opened = (await launcher.launch(const OpenWithApp.system(), path)).started;
    }
    if (!opened) toast(l.errLaunchFailed);
    return;
  }
  if (revealImagePreview(path) || revealTextEditor(path) || revealLargeTextPreview(path) || !_opening.add(path)) return;
  try {
    if (isPreviewableImageFile(name)) {
      final bytes = await readImagePreviewBytes(localFiles, path);
      if (context.mounted) await showImagePreview(context, id: path, name: name, bytes: bytes);
      return;
    }
    final TextFileDocument document;
    try {
      document = await TextFileDocument.open(localFiles, path);
    } on OpFailure catch (error) {
      if (error.code != 'ansiText' || !context.mounted) rethrow;
      await previewLocalText(context, path);
      return;
    }
    if (context.mounted) {
      await showTextEditor(
        context,
        id: path,
        name: name,
        text: document.text,
        source: source,
        save: (text) async {
          await document.save(text);
          return null;
        },
      );
    }
  } on Object catch (error) {
    if (app == null && error is OpFailure && _notForBuiltIn.contains(error.code) && !opensByRunning(name)) {
      if (!(await launcher.launch(const OpenWithApp.system(), path)).started) toast(l.errLaunchFailed);
    } else {
      toast(fileError(l, error));
    }
  } finally {
    _opening.remove(path);
  }
}
