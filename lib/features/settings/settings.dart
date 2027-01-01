import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/theme.dart';
import '../../foundation/data_dir.dart';
import '../../foundation/json_file.dart';
import '../../foundation/result.dart';
import '../../foundation/shortcuts.dart';
import 'domain/background.dart';
import 'domain/quick_bar.dart';
import 'domain/translation_config.dart';

/// Chosen by the Windows runner before the engine starts (ADR-11), so a change applies after a restart.
enum Renderer { skia, impeller }

enum CursorShape { block, underline, bar }

enum RightClick { menu, paste }

enum AiTextStyle { italicFaint, italic, faint, plain }

/// How eagerly AI completion asks the model: the typing pause, the gap between requests and the caps (docs/AI.md §9).
enum AiCompletionSensitivity {
  low(Duration(milliseconds: 800), Duration(seconds: 2), 20, 240),
  medium(Duration(milliseconds: 300), Duration(milliseconds: 500), 40, 600),
  high(Duration(milliseconds: 120), Duration(milliseconds: 200), 60, 1200);

  const AiCompletionSensitivity(this.pause, this.interval, this.perMinute, this.perHour);

  final Duration pause, interval;
  final int perMinute, perHour;
}

enum HostView { grid, list }

enum HostOrder { name, recent }

enum FilesDock { left, right, bottom }

/// What the window's close button does on Windows: ask each time, hide to the tray, or quit.
enum CloseAction { ask, tray, quit }

/// Where updates are looked up and downloaded from (docs/DESIGN.md ADR-21).
enum UpdateRoute { auto, github, mirror }

/// What the runner started with; null where the runner does not choose.
final runningRendererProvider = Provider<Renderer?>((_) => null);

/// When a changed value takes effect, so the panel can say so.
enum ApplyMode { immediate, newSessions, nextConnection, restart }

/// One entry of settings.json: its default, the values it accepts and when a change applies (docs/MODULES.md §7).
/// Capabilities validate against these, so a setting added here is reachable from the palette and, if exposed,
/// the agent without further code.
sealed class SettingDef<T> {
  const SettingDef(this.key, this.defaultValue, {this.apply = ApplyMode.immediate, this.agentExposed = true});

  final String key;
  final T defaultValue;
  final ApplyMode apply;

  /// False for choices that are the user's alone: security trade-offs and platform switches.
  final bool agentExposed;

  bool accepts(Object? raw);

  /// Only called on values [accepts] allowed.
  T decode(Object? raw);
  Object? encode(T value) => value;
  Map<String, Object?> get schema;
}

class EnumSetting<T extends Enum> extends SettingDef<T> {
  const EnumSetting(super.key, super.defaultValue, this.values, {super.apply, super.agentExposed});

  final List<T> values;

  @override
  bool accepts(Object? raw) => raw is String && values.any((v) => v.name == raw);
  @override
  T decode(Object? raw) => values.firstWhere((v) => v.name == raw);
  @override
  Object? encode(T value) => value.name;
  @override
  Map<String, Object?> get schema => {
    'type': 'string',
    'enum': [for (final v in values) v.name],
  };
}

class IntSetting extends SettingDef<int> {
  const IntSetting(super.key, super.defaultValue, this.min, this.max, {super.apply, super.agentExposed});

  final int min, max;

  @override
  bool accepts(Object? raw) => raw is num && raw == raw.roundToDouble() && raw >= min && raw <= max;
  @override
  int decode(Object? raw) => (raw as num).toInt();
  @override
  Map<String, Object?> get schema => {'type': 'integer', 'minimum': min, 'maximum': max};
}

class DoubleSetting extends SettingDef<double> {
  const DoubleSetting(super.key, super.defaultValue, this.min, this.max, {super.apply, super.agentExposed});

  final double min, max;

  @override
  bool accepts(Object? raw) => raw is num && raw >= min && raw <= max;
  @override
  double decode(Object? raw) => (raw as num).toDouble();
  @override
  Map<String, Object?> get schema => {'type': 'number', 'minimum': min, 'maximum': max};
}

class BoolSetting extends SettingDef<bool> {
  const BoolSetting(super.key, super.defaultValue, {super.apply, super.agentExposed});

  @override
  bool accepts(Object? raw) => raw is bool;
  @override
  bool decode(Object? raw) => raw as bool;
  @override
  Map<String, Object?> get schema => {'type': 'boolean'};
}

/// One of [options], or null for "follow the system".
class OptionalChoice extends SettingDef<String?> {
  const OptionalChoice(String key, this.options, {super.apply, super.agentExposed}) : super(key, null);

  final List<String> options;

  @override
  bool accepts(Object? raw) => raw == null || options.contains(raw);
  @override
  String? decode(Object? raw) => raw as String?;
  @override
  Map<String, Object?> get schema => {
    'type': ['string', 'null'],
    'enum': [...options, null],
  };
}

/// A font family name, or null for the default. Only the name is stored; a font that is not installed falls back.
class FontSetting extends SettingDef<String?> {
  const FontSetting(String key, {super.apply, super.agentExposed}) : super(key, null);

  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  @override
  bool accepts(Object? raw) =>
      raw == null || (raw is String && raw.trim().isNotEmpty && raw.length <= 64 && !_control.hasMatch(raw));
  @override
  String? decode(Object? raw) => raw as String?;
  @override
  Map<String, Object?> get schema => {
    'type': ['string', 'null'],
    'maxLength': 64,
  };
}

/// An owned image identifier; arbitrary source paths and URLs are never settings values.
class BackgroundImageSetting extends SettingDef<String?> {
  const BackgroundImageSetting(String key) : super(key, null, agentExposed: false);

  @override
  bool accepts(Object? raw) => raw == null || validBackgroundImageId(raw);
  @override
  String? decode(Object? raw) => raw as String?;
  @override
  Map<String, Object?> get schema => {
    'type': ['string', 'null'],
    'pattern': backgroundImageIdPattern,
  };
}

/// Owned image identifiers in display order: no duplicates, at most [maxItems], nothing but valid identifiers.
class BackgroundGallerySetting extends SettingDef<List<String>> {
  const BackgroundGallerySetting(String key, {this.maxItems = BackgroundImageLimits.galleryItems})
    : super(key, const [], agentExposed: false);

  final int maxItems;

  @override
  bool accepts(Object? raw) =>
      raw is List && raw.length <= maxItems && raw.every(validBackgroundImageId) && raw.toSet().length == raw.length;
  @override
  List<String> decode(Object? raw) => List.unmodifiable([for (final id in raw as List) id as String]);
  @override
  Map<String, Object?> get schema => {
    'type': 'array',
    'items': {'type': 'string', 'pattern': backgroundImageIdPattern},
    'maxItems': maxItems,
    'uniqueItems': true,
  };
}

class FavoriteModelsSetting extends SettingDef<Map<String, List<String>>> {
  const FavoriteModelsSetting() : super('aiFavoriteModels', const {}, agentExposed: false);

  @override
  bool accepts(Object? raw) =>
      raw is Map<String, dynamic> &&
      raw.entries.every((entry) {
        final models = entry.value;
        return entry.key.length <= 4096 &&
            models is List &&
            models.every((model) => model is String && model.isNotEmpty && model.length <= 256);
      });

  @override
  Map<String, List<String>> decode(Object? raw) =>
      Map.unmodifiable((raw as Map<String, dynamic>).map((k, v) => MapEntry(k, List<String>.unmodifiable(v as List))));

  @override
  Map<String, Object?> get schema => {'type': 'object'};
}

/// A saved model or destination name; null means no explicit choice.
class OptionalStringSetting extends SettingDef<String?> {
  const OptionalStringSetting(String key, {this.maxLength = 256, super.agentExposed}) : super(key, null);

  final int maxLength;
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  @override
  bool accepts(Object? raw) =>
      raw == null || (raw is String && raw.trim().isNotEmpty && raw.length <= maxLength && !_control.hasMatch(raw));
  @override
  String? decode(Object? raw) => raw as String?;
  @override
  Map<String, Object?> get schema => {
    'type': ['string', 'null'],
    'maxLength': maxLength,
  };
}

enum McpApprovalMode { model, host, automatic }

enum McpIdleTimeout {
  oneHour(1),
  fourHours(4),
  eightHours(8),
  twelveHours(12);

  const McpIdleTimeout(this.hours);

  final int hours;
}

class McpHostSetting extends SettingDef<Map<String, String>> {
  const McpHostSetting() : super('mcpHosts', const {}, agentExposed: false);

  static final _digest = RegExp(r'^[a-f0-9]{64}$');

  @override
  bool accepts(Object? raw) =>
      raw is Map &&
      raw.length <= 1000 &&
      raw.entries.every((entry) {
        final id = entry.key, digest = entry.value;
        return id is String && id.isNotEmpty && id.length <= 128 && digest is String && _digest.hasMatch(digest);
      });

  @override
  Map<String, String> decode(Object? raw) => Map.unmodifiable((raw as Map).cast<String, String>());

  @override
  Map<String, Object?> get schema => const {'type': 'object'};
}

/// User-chosen keys, keyed by [AppShortcutAction]; missing actions keep their platform default.
class ShortcutSetting extends SettingDef<Map<String, String>> {
  const ShortcutSetting(String key) : super(key, const {}, agentExposed: false);

  @override
  bool accepts(Object? raw) {
    if (raw is! Map || raw.length > AppShortcutAction.values.length) return false;
    final seen = <String>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! String) return false;
      if (!AppShortcutAction.values.asNameMap().containsKey(entry.key)) return false;
      final binding = ShortcutBinding.parse(entry.value as String);
      if (binding == null || !seen.add(binding.encode())) return false;
    }
    return true;
  }

  @override
  Map<String, String> decode(Object? raw) => Map.unmodifiable({
    for (final entry in (raw as Map).entries)
      entry.key as String: ShortcutBinding.parse(entry.value as String)!.encode(),
  });
  @override
  Map<String, Object?> get schema => {
    'type': 'object',
    'maxProperties': AppShortcutAction.values.length,
    'additionalProperties': {'type': 'string'},
  };
}

class QuickBarSetting extends SettingDef<QuickBarConfig> {
  const QuickBarSetting() : super('quickBar', const QuickBarConfig(), agentExposed: false);

  static bool _id(Object? id) => id is String && id.trim().isNotEmpty && id.length <= 128;

  /// A usable binding needs a modifier, so plain typing never fires a snippet.
  static String? _binding(Object? raw) {
    if (raw is! String) return null;
    final binding = ShortcutBinding.parse(raw);
    if (binding == null || (!binding.control && !binding.alt && !binding.meta)) return null;
    return binding.encode();
  }

  @override
  bool accepts(Object? raw) {
    if (raw is! Map || raw['visible'] is! bool) return false;
    if (raw.containsKey('items')) return _acceptsLegacy(raw);
    if (raw.keys.any((key) => !{'visible', 'pinned', 'shortcuts'}.contains(key))) return false;
    final pinned = raw['pinned'] ?? const [];
    final shortcuts = raw['shortcuts'] ?? const {};
    if (pinned is! List || pinned.length > QuickBarConfig.maxPinned) return false;
    if (!pinned.every(_id) || pinned.toSet().length != pinned.length) return false;
    if (shortcuts is! Map || shortcuts.length > QuickBarConfig.maxShortcuts) return false;
    final bindings = <String>{};
    for (final MapEntry(:key, :value) in shortcuts.entries) {
      final binding = _binding(value);
      if (!_id(key) || binding == null || !bindings.add(binding)) return false;
    }
    return true;
  }

  bool _acceptsLegacy(Map raw) {
    final items = raw['items'];
    if (items is! List || items.length > 128) return false;
    final ids = <String>{}, bindings = <String>{};
    for (final item in items) {
      if (item is! Map || !_id(item['snippetId']) || !ids.add(item['snippetId'] as String)) return false;
      final shortcut = item['shortcut'];
      if (shortcut != null) {
        final binding = _binding(shortcut);
        if (binding == null || !bindings.add(binding)) return false;
      }
    }
    return true;
  }

  @override
  QuickBarConfig decode(Object? raw) {
    final config = QuickBarConfig.fromJson((raw as Map).cast<String, dynamic>());
    return config.copyWith(
      shortcuts: {for (final MapEntry(:key, :value) in config.shortcuts.entries) key: _binding(value)!},
    );
  }

  @override
  Object? encode(QuickBarConfig value) => value.toJson();

  @override
  Map<String, Object?> get schema => const {
    'type': 'object',
    'required': ['visible'],
    'properties': {
      'visible': {'type': 'boolean'},
      'pinned': {
        'type': 'array',
        'maxItems': QuickBarConfig.maxPinned,
        'uniqueItems': true,
        'items': {'type': 'string', 'minLength': 1, 'maxLength': 128},
      },
      'shortcuts': {
        'type': 'object',
        'maxProperties': QuickBarConfig.maxShortcuts,
        'additionalProperties': {'type': 'string'},
      },
    },
    'additionalProperties': false,
  };
}

class TranslationConfigSetting extends SettingDef<TranslationConfig> {
  const TranslationConfigSetting(String key) : super(key, const TranslationConfig(), agentExposed: false);

  @override
  bool accepts(Object? raw) {
    try {
      TranslationConfig.fromJson(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  @override
  TranslationConfig decode(Object? raw) => TranslationConfig.fromJson(raw);
  @override
  Object? encode(TranslationConfig value) => value.toJson();
  @override
  Map<String, Object?> get schema => {
    'type': 'object',
    'additionalProperties': false,
    'required': ['provider', 'endpoint', 'model', 'region', 'deepLFree'],
    'properties': {
      'provider': {
        'type': 'string',
        'enum': [for (final provider in TranslationProvider.values) provider.name],
      },
      'endpoint': {'type': 'string', 'maxLength': 2048},
      'model': {'type': 'string', 'maxLength': 128},
      'region': {'type': 'string', 'maxLength': 64},
      'deepLFree': {'type': 'boolean'},
    },
  };
}

abstract final class SettingKeys {
  static const themeMode = EnumSetting('themeMode', ThemeMode.system, ThemeMode.values);
  static const accent = EnumSetting('accent', Accent.blue, Accent.values);

  /// Shape and layering, orthogonal to [accent] (docs/UI.md §2).
  static const interfaceStyle = EnumSetting('interfaceStyle', InterfaceStyle.clear, InterfaceStyle.values);
  static const locale = OptionalChoice('locale', ['zh', 'en']);
  static const renderer = EnumSetting(
    'renderer',
    Renderer.skia,
    Renderer.values,
    apply: ApplyMode.restart,
    agentExposed: false,
  );

  static const uiScale = DoubleSetting('uiScale', 1, .8, 1.5);

  /// Off, overlay-only or full motion; the user's own preference.
  static const motion = EnumSetting('motion', MotionLevel.full, MotionLevel.values, agentExposed: false);

  /// Masks IP addresses across the interface; the agent must not turn this off.
  static const privacyMode = BoolSetting('privacyMode', false, agentExposed: false);
  static const uiFontFamily = FontSetting('uiFontFamily');
  static const uiFontSize = DoubleSetting('uiFontSize', AppFonts.uiSize, AppFonts.uiSizeMin, AppFonts.uiSizeMax);

  static const backgroundGallery = BackgroundGallerySetting('backgroundGallery');
  static const appBackgroundImage = BackgroundImageSetting('appBackgroundImage');
  static const appBackgroundOpacity = DoubleSetting('appBackgroundOpacity', BackgroundImageLimits.opacity, 0, 1);
  static const terminalBackgroundImage = BackgroundImageSetting('terminalBackgroundImage');
  static const terminalBackgroundOpacity = DoubleSetting(
    'terminalBackgroundOpacity',
    BackgroundImageLimits.opacity,
    0,
    1,
  );

  static const terminalFontFamily = FontSetting('terminalFontFamily');

  /// The terminal's font size; the key predates the interface size.
  static const fontSize = DoubleSetting('fontSize', 14, 8, 32);
  static const scrollback = IntSetting('scrollback', 2000, 500, 20000, apply: ApplyMode.newSessions);
  static const cursorShape = EnumSetting('cursorShape', CursorShape.block, CursorShape.values);
  static const copyOnSelect = BoolSetting('copyOnSelect', false);
  static const keywordHighlight = BoolSetting('keywordHighlight', true);

  /// Words marked beside the built-in ones, separated by commas or spaces.
  static const highlightKeywords = OptionalStringSetting('highlightKeywords', maxLength: 1024);
  static const rightClick = EnumSetting('rightClick', RightClick.menu, RightClick.values);

  /// Guards against pasting commands that run at once; not the agent's to turn off.
  static const confirmPaste = BoolSetting('confirmPaste', true, agentExposed: false);
  static const aiTextStyle = EnumSetting('aiTextStyle', AiTextStyle.italicFaint, AiTextStyle.values);

  /// Whether Airy and inline AI tasks reveal replies progressively as tokens arrive.
  static const aiInlineCompatibility = BoolSetting('aiInlineCompatibility', false, agentExposed: false);
  static const aiStreamOutput = BoolSetting('aiStreamOutput', true);

  /// User-confirmed exception to individual tool approvals in automatic modes only.
  static const aiSkipApprovals = BoolSetting('aiSkipApprovals', false, agentExposed: false);

  /// Masks secret-like values in what AI tools return and refuses credential locations; only the user may turn it off.
  static const aiSecretFilter = BoolSetting('aiSecretFilter', true, agentExposed: false);

  /// How many commands one inline AI task may run; the AI must not raise its own limit.
  static const aiTaskSteps = IntSetting('aiTaskSteps', 12, 1, 100, agentExposed: false);
  static const aiCompletionSensitivity = EnumSetting(
    'aiCompletionSensitivity',
    AiCompletionSensitivity.medium,
    AiCompletionSensitivity.values,
  );

  /// Airy stops for the user's go-ahead after this many model requests; 0 never pauses. The AI must not change it.
  static const aiAgentPauseSteps = IntSetting('aiAgentPauseSteps', 0, 0, 1000, agentExposed: false);

  /// Tool calls beyond this many in one model reply are handed back for a later batch.
  static const aiAgentToolBatch = IntSetting('aiAgentToolBatch', 25, 1, 100, agentExposed: false);

  /// Draws the newest matching history entry after the cursor at once; local only, no AI.
  static const historyGhost = BoolSetting('historyGhost', true);

  /// Keeps submitted commands per host in command_history.json; turning it off deletes the file.
  static const persistentHistory = BoolSetting('persistentHistory', false, agentExposed: false);
  static const completionPopupDraggable = BoolSetting('completionPopupDraggable', true, agentExposed: false);
  static const completionPopupRememberPosition = BoolSetting(
    'completionPopupRememberPosition',
    false,
    agentExposed: false,
  );
  static const completionPopupOpacity = DoubleSetting('completionPopupOpacity', 1, .3, 1, agentExposed: false);
  static const completionTranslation = BoolSetting('completionTranslation', true, agentExposed: false);
  static const completionTranslationConcurrency = IntSetting(
    'completionTranslationConcurrency',
    0,
    0,
    32,
    agentExposed: false,
  );
  static const completionTranslationConfig = TranslationConfigSetting('completionTranslationConfig');

  static const connectTimeout = IntSetting('connectTimeout', 20, 5, 120, apply: ApplyMode.nextConnection);
  static const keepAlive = IntSetting('keepAlive', 30, 0, 300, apply: ApplyMode.nextConnection);
  static const idleTtl = IntSetting('idleTtl', 60, 0, 300);
  static const autoReconnect = BoolSetting('autoReconnect', false);

  static const hostView = EnumSetting('hostView', HostView.grid, HostView.values);
  static const hostOrder = EnumSetting('hostOrder', HostOrder.name, HostOrder.values);

  static const showMonitor = BoolSetting('showMonitor', true);

  /// The files panel beside every terminal tab; where it docks and how big it is are separate.
  static const showFiles = BoolSetting('showFiles', false);
  static const followTerminalDirectory = BoolSetting('followTerminalDirectory', true, agentExposed: false);

  /// Seconds between monitor samples; the panel offers 1, 2, 3, 5 and 10.
  static const monitorInterval = IntSetting('monitorInterval', 3, 1, 10);

  /// Shown smaller while the window leaves no room for it; the stored value stays.
  static const monitorWidth = DoubleSetting(
    'monitorWidth',
    WorkspaceSize.monitor,
    WorkspaceSize.monitorMin,
    WorkspaceSize.monitorMax,
  );
  static const filesDock = EnumSetting('filesDock', FilesDock.bottom, FilesDock.values);

  /// Asks after files are dragged to another folder or pane, before they are moved or copied.
  static const confirmFileDrop = BoolSetting('confirmFileDrop', true, agentExposed: false);

  /// File list columns, shared by every pane; shown smaller while a pane has no room for them.
  static const fileModifiedWidth = DoubleSetting(
    'fileModifiedWidth',
    WorkspaceSize.fileModified,
    56,
    400,
    agentExposed: false,
  );
  static const fileSizeWidth = DoubleSetting('fileSizeWidth', WorkspaceSize.fileSize, 48, 400, agentExposed: false);
  static const fileModeWidth = DoubleSetting('fileModeWidth', WorkspaceSize.fileMode, 56, 400, agentExposed: false);
  static const navigationExpanded = BoolSetting('navigationExpanded', false);
  static const navigationWidth = DoubleSetting(
    'navigationWidth',
    WorkspaceSize.navigationExpanded,
    WorkspaceSize.navigationMin,
    WorkspaceSize.navigationMax,
  );

  /// Asks before every quit; running transfers, unsaved edits and tunnels ask regardless.
  static const confirmQuit = BoolSetting('confirmQuit', true, agentExposed: false);

  /// Chosen in the close dialog with "don't remind me again"; set back to ask to be asked again.
  static const closeAction = EnumSetting('closeAction', CloseAction.ask, CloseAction.values, agentExposed: false);

  /// Fetches and unpacks a new release in the background where the build can apply it itself.
  static const autoUpdate = BoolSetting('autoUpdate', true, agentExposed: false);

  static const updateRoute = EnumSetting('updateRoute', UpdateRoute.auto, UpdateRoute.values, agentExposed: false);

  static const showHidden = BoolSetting('showHidden', true);

  /// The import dialog has opened by itself once, for an empty host library (docs/HOST_IMPORT.md).
  static const importOffered = BoolSetting('importOffered', false, agentExposed: false);
  static const transferConcurrency = IntSetting('transferConcurrency', 3, 1, 8);

  /// The last Agent model chosen in the panel; kept only for the same protocol and endpoint.
  static const aiFavoriteModels = FavoriteModelsSetting();
  static const agentModel = OptionalStringSetting('agentModel', maxLength: 256, agentExposed: false);
  static const agentModelEndpoint = OptionalStringSetting('agentModelEndpoint', maxLength: 4096, agentExposed: false);

  /// User overrides; actions not present use their platform default.
  static const shortcuts = ShortcutSetting('shortcuts');
  static const quickBar = QuickBarSetting();

  /// Starts snippet tree folders collapsed instead of expanding level-1 folders by default.
  static const snippetsCollapsedByDefault = BoolSetting('snippetsCollapsedByDefault', false);

  static const mcpEnabled = BoolSetting('mcpEnabled', false, agentExposed: false);
  static const mcpPort = IntSetting('mcpPort', 47826, 1024, 65535, agentExposed: false);
  static const mcpMode = EnumSetting('mcpMode', McpApprovalMode.host, McpApprovalMode.values, agentExposed: false);
  static const mcpHosts = McpHostSetting();
  static const mcpIdleTimeout = EnumSetting(
    'mcpIdleTimeout',
    McpIdleTimeout.fourHours,
    McpIdleTimeout.values,
    agentExposed: false,
  );

  static const linkEnabled = BoolSetting('linkEnabled', false, agentExposed: false);
  static const linkPort = IntSetting('linkPort', 47827, 1024, 65535, agentExposed: false);
  static const linkDiscovery = BoolSetting('linkDiscovery', true, agentExposed: false);
  static const linkDeviceName = OptionalStringSetting('linkDeviceName', maxLength: 64, agentExposed: false);

  static const mobileKeepScreenOn = BoolSetting('mobileKeepScreenOn', true, agentExposed: false);
  static const mobileKeepAlive = BoolSetting('mobileKeepAlive', true, agentExposed: false);
  static const mobileHaptics = BoolSetting('mobileHaptics', true, agentExposed: false);
  static const mobileBiometricLock = BoolSetting('mobileBiometricLock', false, agentExposed: false);

  /// Upright file panes sit side by side instead of stacked; turned, they always do.
  static const mobileFilesColumns = BoolSetting('mobileFilesColumns', false, agentExposed: false);

  /// The tablet terminal keeps the file panel docked below the shell until it is closed (docs/MOBILE.md §3.2.1).
  static const mobileTabletFilesOpen = BoolSetting('mobileTabletFilesOpen', true, agentExposed: false);

  static const List<SettingDef<Object?>> all = [
    mcpEnabled,
    mcpPort,
    mcpMode,
    mcpHosts,
    mcpIdleTimeout,
    linkEnabled,
    linkPort,
    linkDiscovery,
    linkDeviceName,
    mobileKeepScreenOn,
    mobileKeepAlive,
    mobileHaptics,
    mobileBiometricLock,
    mobileFilesColumns,
    mobileTabletFilesOpen,
    themeMode,
    accent,
    interfaceStyle,
    locale,
    renderer,
    uiScale,
    motion,
    privacyMode,
    uiFontFamily,
    uiFontSize,
    backgroundGallery,
    appBackgroundImage,
    appBackgroundOpacity,
    terminalBackgroundImage,
    terminalBackgroundOpacity,
    terminalFontFamily,
    fontSize,
    scrollback,
    cursorShape,
    copyOnSelect,
    keywordHighlight,
    highlightKeywords,
    rightClick,
    confirmPaste,
    aiTextStyle,
    aiInlineCompatibility,
    aiStreamOutput,
    aiSkipApprovals,
    aiSecretFilter,
    aiTaskSteps,
    aiCompletionSensitivity,
    aiAgentPauseSteps,
    aiAgentToolBatch,
    historyGhost,
    persistentHistory,
    completionPopupDraggable,
    completionPopupRememberPosition,
    completionPopupOpacity,
    completionTranslation,
    completionTranslationConcurrency,
    completionTranslationConfig,
    connectTimeout,
    keepAlive,
    idleTtl,
    autoReconnect,
    hostView,
    hostOrder,
    showMonitor,
    showFiles,
    followTerminalDirectory,
    monitorInterval,
    monitorWidth,
    filesDock,
    confirmFileDrop,
    fileModifiedWidth,
    fileSizeWidth,
    fileModeWidth,
    navigationExpanded,
    navigationWidth,
    confirmQuit,
    closeAction,
    autoUpdate,
    updateRoute,
    showHidden,
    importOffered,
    transferConcurrency,
    agentModel,
    agentModelEndpoint,
    aiFavoriteModels,
    shortcuts,
    quickBar,
    snippetsCollapsedByDefault,
  ];

  static SettingDef<Object?>? byKey(String key) => all.where((d) => d.key == key).firstOrNull;
}

class Settings {
  const Settings([this._values = const {}, this._unreadable = const {}]);

  /// Only accepted, decoded values; anything missing is the default.
  final Map<String, Object?> _values;

  /// Entries this build cannot use, kept verbatim: a setting a newer version wrote, a value this
  /// build's range rejects, or a key that no longer exists. A rewrite must never drop them, because
  /// the build that understands them may read the file next (docs/MODULES.md §7).
  final Map<String, Object?> _unreadable;

  /// Belongs to the file format, never to [SettingKeys].
  static const _envelope = {'schemaVersion', 'revision'};

  T get<T>(SettingDef<T> d) => _values.containsKey(d.key) ? _values[d.key] as T : d.defaultValue;

  ThemeMode get themeMode => get(SettingKeys.themeMode);
  Accent get accent => get(SettingKeys.accent);
  InterfaceStyle get interfaceStyle => get(SettingKeys.interfaceStyle);
  String? get locale => get(SettingKeys.locale);
  Renderer get renderer => get(SettingKeys.renderer);
  double get fontSize => get(SettingKeys.fontSize);
  String? get uiFontFamily => get(SettingKeys.uiFontFamily);
  double get uiFontSize => get(SettingKeys.uiFontSize);
  double get uiScale => get(SettingKeys.uiScale);
  MotionLevel get motion => get(SettingKeys.motion);
  bool get privacyMode => get(SettingKeys.privacyMode);
  String? get terminalFontFamily => get(SettingKeys.terminalFontFamily);
  Map<String, String> get shortcuts => get(SettingKeys.shortcuts);

  /// A changed value replaces the raw form kept for it, so the stored file follows the choice.
  Settings copyWith(Map<String, Object?> decoded) => Settings(
    {..._values, ...decoded},
    {
      for (final entry in _unreadable.entries)
        if (!decoded.containsKey(entry.key)) entry.key: entry.value,
    },
  );

  /// An unusable value keeps its raw form and reads as the default, rather than failing the start or
  /// being dropped on the next write.
  factory Settings.fromJson(Map<String, dynamic> j) {
    final values = <String, Object?>{};
    final unreadable = <String, Object?>{};
    for (final MapEntry(:key, :value) in j.entries) {
      final definition = SettingKeys.byKey(key);
      if (definition == null) {
        if (!_envelope.contains(key)) unreadable[key] = value;
      } else if (definition.accepts(value)) {
        values[key] = definition.decode(value);
      } else {
        unreadable[key] = value;
      }
    }
    // Up to 0.6.1 this was a pause in milliseconds.
    if (j['aiCompletionDelay'] case final num delay when !j.containsKey(SettingKeys.aiCompletionSensitivity.key)) {
      values[SettingKeys.aiCompletionSensitivity.key] = delay <= 300
          ? AiCompletionSensitivity.high
          : delay <= 800
          ? AiCompletionSensitivity.medium
          : AiCompletionSensitivity.low;
    }
    return Settings(values, unreadable);
  }

  Map<String, dynamic> toJson() => {
    ..._unreadable,
    'schemaVersion': 1,
    for (final d in SettingKeys.all)
      if (!_unreadable.containsKey(d.key)) d.key: d.encode(get(d)),
  };
}

final settingsProvider = NotifierProvider<SettingsNotifier, Settings>(SettingsNotifier.new);

class SettingsNotifier extends Notifier<Settings> {
  late final JsonFile _file = JsonFile(
    '${ref.read(dataDirProvider)}/settings.json',
    backups: true,
    // Only the file's structure is fatal. An unusable value is kept verbatim by [Settings] and shown
    // as its default; rejecting it would restore an older snapshot and drop every change after it.
    validate: (json) {},
  );

  /// The file behind this state, for restoring a snapshot from settings.
  JsonFile get storage => _file;

  @override
  Settings build() => Settings.fromJson(_file.read() ?? const {});

  Future<void> _pending = Future.value();
  Future<void> get saved => _pending.then((_) => _file.idle);
  int get revision => _file.revision;

  Future<void> _change(Map<String, Object?> decoded, {int? expectedRevision}) {
    final next = _pending.then((_) async {
      final settings = state.copyWith(decoded);
      if (_conflictsAfter(decoded, settings)) throw ArgumentError('shortcut');
      await _file.write(settings.toJson(), expectedRevision: expectedRevision);
      state = settings;
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> set<T>(SettingDef<T> d, T value) {
    if (!d.accepts(d.encode(value))) throw ArgumentError.value(value, d.key);
    return _change({d.key: value});
  }

  /// Applies JSON values all or nothing. With [exposedOnly], settings kept from the agent are refused too.
  Future<Result<void>> patch(Map<String, Object?> raw, {bool exposedOnly = false, int? expectedRevision}) async {
    final decoded = <String, Object?>{};
    for (final MapEntry(:key, :value) in raw.entries) {
      final d = SettingKeys.byKey(key);
      if (d == null || (exposedOnly && !d.agentExposed)) return Err(AppError('unknownSetting', detail: key));
      if (!d.accepts(value)) return Err(AppError('invalidArgument', detail: key));
      decoded[key] = d.decode(value);
    }
    if (_conflictsAfter(decoded, state.copyWith(decoded))) {
      return Err(AppError('invalidArgument', detail: 'shortcuts conflict with quick bar'));
    }
    await _change(decoded, expectedRevision: expectedRevision);
    return const Ok(null);
  }

  /// Only a write to the shortcuts themselves is refused, so a conflict already on disk never blocks other settings.
  bool _conflictsAfter(Map<String, Object?> decoded, Settings settings) =>
      (decoded.containsKey(SettingKeys.shortcuts.key) || decoded.containsKey(SettingKeys.quickBar.key)) &&
      !_settingsShortcutsAreCompatible(settings);

  bool _settingsShortcutsAreCompatible(Settings settings) {
    final bindings = <String>{};
    for (final shortcut in settings.get(SettingKeys.quickBar).shortcuts.values) {
      final binding = ShortcutBinding.parse(shortcut);
      if (binding == null ||
          !bindings.add(binding.encode()) ||
          AppShortcuts.conflictWithAny(settings.shortcuts, binding) != null) {
        return false;
      }
    }
    return true;
  }
}
