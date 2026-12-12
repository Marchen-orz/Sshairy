import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/interface_style.dart';
import '../../../foundation/data_dir.dart';
import '../settings.dart';

/// Whether the one-time interface style intro has been answered (docs/UI.md §5). Kept in its own file so it never
/// touches settings.json revisions or backups; unreadable reads as not shown.
abstract class StyleIntroStore {
  bool load();
  Future<void> markShown();
}

class FileStyleIntroStore implements StyleIntroStore {
  FileStyleIntroStore(this.path);

  final String path;

  @override
  bool load() {
    try {
      final file = File(path);
      return file.existsSync() && (jsonDecode(file.readAsStringSync()) as Map)['shown'] == true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> markShown() async {
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode({'shown': true}), flush: true);
    } on Object {
      // A lost flag only means the card may appear once more.
    }
  }
}

final styleIntroStoreProvider = Provider<StyleIntroStore>(
  (ref) => FileStyleIntroStore('${ref.read(dataDirProvider)}/style_intro.json'),
);

class StyleIntroState {
  const StyleIntroState({required this.answered, this.visible = false});

  final bool answered, visible;
}

class StyleIntroNotifier extends Notifier<StyleIntroState> {
  @override
  StyleIntroState build() => StyleIntroState(answered: ref.read(styleIntroStoreProvider).load());

  /// The update guide: shows the card as soon as nothing else is in the way.
  void offer({required bool canShow}) {
    if (state.answered || state.visible) return;
    if (ref.read(settingsProvider).interfaceStyle != InterfaceStyle.clear) {
      // Someone found the style on their own; the card has nothing to offer.
      state = const StyleIntroState(answered: true);
      unawaited(ref.read(styleIntroStoreProvider).markShown());
      return;
    }
    if (canShow) state = const StyleIntroState(answered: false, visible: true);
  }

  Future<void> tryCumulus() async {
    await ref.read(settingsProvider.notifier).set(SettingKeys.interfaceStyle, InterfaceStyle.cumulus);
    await _answer();
  }

  Future<void> keep() => _answer();

  Future<void> _answer() {
    state = const StyleIntroState(answered: true);
    return ref.read(styleIntroStoreProvider).markShown();
  }
}

final styleIntroProvider = NotifierProvider<StyleIntroNotifier, StyleIntroState>(StyleIntroNotifier.new);
