import 'package:file_selector/file_selector.dart' as selector;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Widget tests replace this to skip the system folder dialog.
final dataFolderPickerProvider = Provider<Future<String?> Function(String initial)>(
  (_) =>
      (initial) => selector.getDirectoryPath(initialDirectory: initial),
);
