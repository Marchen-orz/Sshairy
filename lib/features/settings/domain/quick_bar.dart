/// Local quick bar state: which snippets sit on the bar, in order, and which snippets have a key.
class QuickBarConfig {
  const QuickBarConfig({this.visible = true, this.pinned = const [], this.shortcuts = const {}});

  static const maxPinned = 32;
  static const maxShortcuts = 128;

  final bool visible;
  final List<String> pinned;

  /// Snippet id to encoded key binding; a snippet need not be pinned to have one.
  final Map<String, String> shortcuts;

  bool isPinned(String id) => pinned.contains(id);
  bool get full => pinned.length >= maxPinned;

  QuickBarConfig copyWith({bool? visible, List<String>? pinned, Map<String, String>? shortcuts}) => QuickBarConfig(
    visible: visible ?? this.visible,
    pinned: List.unmodifiable(pinned ?? this.pinned),
    shortcuts: Map.unmodifiable(shortcuts ?? this.shortcuts),
  );

  QuickBarConfig withPin(String id, bool pin) =>
      copyWith(pinned: pin ? [...pinned.where((p) => p != id), id] : pinned.where((p) => p != id).toList());

  QuickBarConfig withShortcut(String id, String? shortcut) => copyWith(
    shortcuts: {...shortcuts}
      ..removeWhere((key, _) => key == id)
      ..addAll({id: ?shortcut}),
  );

  /// Drops everything that refers to [id], for a deleted snippet.
  QuickBarConfig without(String id) => withPin(id, false).withShortcut(id, null);

  Map<String, Object?> toJson() => {'visible': visible, 'pinned': pinned, 'shortcuts': shortcuts};

  factory QuickBarConfig.fromJson(Map<String, dynamic> json) {
    // The #11 format kept one list of {snippetId, sendMode, shortcut}; its send mode now belongs to the snippet.
    final legacy = json['items'];
    if (legacy is List) {
      final items = [for (final item in legacy) (item as Map).cast<String, dynamic>()];
      return QuickBarConfig(
        visible: json['visible'] as bool,
        pinned: List.unmodifiable([for (final item in items.take(maxPinned)) item['snippetId'] as String]),
        shortcuts: Map.unmodifiable({
          for (final item in items)
            if (item['shortcut'] is String) item['snippetId'] as String: item['shortcut'] as String,
        }),
      );
    }
    return QuickBarConfig(
      visible: json['visible'] as bool,
      pinned: List.unmodifiable((json['pinned'] as List? ?? const []).cast<String>()),
      shortcuts: Map.unmodifiable((json['shortcuts'] as Map? ?? const {}).cast<String, String>()),
    );
  }
}
