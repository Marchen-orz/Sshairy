enum QuickBarSendMode { text, sequence }

class QuickBarItem {
  const QuickBarItem({required this.snippetId, this.sendMode = QuickBarSendMode.text, this.shortcut});

  final String snippetId;
  final QuickBarSendMode sendMode;
  final String? shortcut;

  QuickBarItem copyWith({QuickBarSendMode? sendMode, String? shortcut, bool clearShortcut = false}) => QuickBarItem(
    snippetId: snippetId,
    sendMode: sendMode ?? this.sendMode,
    shortcut: clearShortcut ? null : shortcut ?? this.shortcut,
  );

  Map<String, Object?> toJson() => {
    'snippetId': snippetId,
    'sendMode': sendMode.name,
    if (shortcut != null) 'shortcut': shortcut,
  };

  factory QuickBarItem.fromJson(Map<String, dynamic> json) => QuickBarItem(
    snippetId: json['snippetId'] as String,
    sendMode: QuickBarSendMode.values.byName((json['sendMode'] as String?) ?? 'text'),
    shortcut: json['shortcut'] as String?,
  );
}

class QuickBarConfig {
  const QuickBarConfig({this.visible = true, this.items = const []});

  final bool visible;
  final List<QuickBarItem> items;

  QuickBarConfig copyWith({bool? visible, List<QuickBarItem>? items}) =>
      QuickBarConfig(visible: visible ?? this.visible, items: List.unmodifiable(items ?? this.items));

  Map<String, Object?> toJson() => {
    'visible': visible,
    'items': [for (final item in items) item.toJson()],
  };

  factory QuickBarConfig.fromJson(Map<String, dynamic> json) => QuickBarConfig(
    visible: json['visible'] as bool,
    items: List.unmodifiable([
      for (final item in json['items'] as List) QuickBarItem.fromJson((item as Map).cast<String, dynamic>()),
    ]),
  );
}
