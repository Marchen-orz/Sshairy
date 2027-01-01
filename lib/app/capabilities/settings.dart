import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/theme.dart';
import '../../design/style_preview.dart';
import '../../design/theme_names.dart';
import '../../foundation/result.dart';
import '../../foundation/json_file.dart';
import '../../l10n/app_localizations.dart';
import '../../features/capabilities/api.dart';
import '../../features/settings/api.dart';

/// Both read and write through [SettingKeys]; an agent only sees and changes settings marked as exposed.
List<Capability> settingsCapabilities(Ref ref) => [
  FunctionCapability('settings.get', Effect.query, agentExposed: true, externalAgentExposed: true, (_, c) async {
    final s = ref.read(settingsProvider);
    final language = s.locale ?? PlatformDispatcher.instance.locale.languageCode;
    final locale = language == 'zh' ? 'zh' : 'en';
    final l = lookupAppLocalizations(Locale(locale));
    return Ok({
      'revision': ref.read(settingsProvider.notifier).revision,
      'settings': {
        for (final d in SettingKeys.all)
          if (!c.origin.isAgent || d.agentExposed) d.key: d.encode(s.get(d)),
      },
      if (c.origin.isAgent) ...{
        'locale': locale,
        'definitions': {
          for (final d in SettingKeys.all)
            if (d.agentExposed) d.key: settingDescription(d, l),
        },
      },
    });
  }),
  FunctionCapability(
    'settings.patch',
    Effect.localChange,
    agentExposed: true,
    externalAgentExposed: true,
    inputSchema: {
      'type': 'object',
      'additionalProperties': false,
      'properties': {
        for (final d in SettingKeys.all)
          if (d.agentExposed) d.key: d.schema,
        'expectedRevision': {'type': 'integer', 'minimum': 0},
      },
      'required': ['expectedRevision'],
    },
    (a, c) async {
      final patch = {...a.raw}..remove('expectedRevision');
      String encoded(String key) =>
          jsonEncode(SettingKeys.byKey(key)!.encode(ref.read(settingsProvider).get(SettingKeys.byKey(key)!)));
      final before = {
        for (final key in patch.keys)
          if (SettingKeys.byKey(key) != null) key: encoded(key),
      };
      try {
        final result = await ref
            .read(settingsProvider.notifier)
            .patch(
              patch,
              exposedOnly: c.origin.isAgent,
              expectedRevision: c.origin.isAgent
                  ? a.require<int>('expectedRevision')
                  : a.optional<int>('expectedRevision'),
            );
        if (result is Err || c.origin != Origin.agent) return result;
        // Airy's own record of the change, so the user can undo it; the runtime keeps it from the model.
        return Ok({
          'undo': {
            'capability': 'settings.restore',
            'args': {
              'before': before,
              'after': {for (final key in before.keys) key: encoded(key)},
            },
          },
        });
      } on JsonFileError catch (error) {
        return Err(AppError(error.kind.name));
      }
    },
  ),
  // Undoes one of Airy's changes for the user: a key goes back only while it still holds the value Airy set.
  FunctionCapability('settings.restore', Effect.localChange, (a, c) async {
    if (c.origin.isAgent) return const Err(AppError('notExposed'));
    final before = a.require<Map<String, Object?>>('before'), after = a.require<Map<String, Object?>>('after');
    final settings = ref.read(settingsProvider);
    final restore = <String, Object?>{};
    final conflicts = <String>[];
    for (final MapEntry(:key, :value) in before.entries) {
      final d = SettingKeys.byKey(key);
      if (d == null || value is! String || after[key] is! String) continue;
      if (jsonEncode(d.encode(settings.get(d))) == after[key]) {
        restore[key] = jsonDecode(value);
      } else {
        conflicts.add(key);
      }
    }
    if (restore.isNotEmpty) {
      try {
        final result = await ref.read(settingsProvider.notifier).patch(restore);
        if (result case Err(:final error)) return Err(error);
      } on JsonFileError catch (error) {
        return Err(AppError(error.kind.name));
      }
    }
    return Ok({'restored': restore.length, 'conflicts': conflicts.length});
  }),
];

/// Uses the same localized strings and stable values as the settings controls.
Map<String, Object?> settingDescription(SettingDef<Object?> d, AppLocalizations l) {
  final label = switch (d.key) {
    'themeMode' => l.theme,
    'accent' => l.accent,
    'interfaceStyle' => l.interfaceStyle,
    'locale' => l.language,
    'uiScale' => l.uiScale,
    'uiFontFamily' => l.uiFont,
    'uiFontSize' => l.uiFontSize,
    'appBackgroundOpacity' => '${l.appBackgroundImage} · ${l.backgroundOpacity}',
    'terminalBackgroundOpacity' => '${l.terminalBackgroundImage} · ${l.backgroundOpacity}',
    'terminalFontFamily' => l.terminalFont,
    'fontSize' => l.fontSize,
    'scrollback' => l.scrollback,
    'cursorShape' => l.cursorShape,
    'copyOnSelect' => l.copyOnSelect,
    'keywordHighlight' => l.keywordHighlight,
    'highlightKeywords' => l.highlightKeywords,
    'rightClick' => l.rightClick,
    'aiTextStyle' => l.aiTextStyle,
    'aiStreamOutput' => l.aiStreamOutput,
    'aiCompletionSensitivity' => l.aiCompletionSensitivity,
    'historyGhost' => l.historyGhost,
    'connectTimeout' => l.connectTimeout,
    'keepAlive' => l.keepAlive,
    'idleTtl' => l.idleTtl,
    'autoReconnect' => l.autoReconnect,
    'hostView' => '${l.hosts} · ${l.gridView} / ${l.listView}',
    'hostOrder' => '${l.sortName} / ${l.sortRecent}',
    'monitorWidth' => l.resizeMonitor,
    'navigationWidth' => l.resizeNavigation,
    'showMonitor' => l.monitor,
    'showFiles' => l.files,
    'monitorInterval' => l.monitorInterval,
    'filesDock' => l.filesDock,
    'navigationExpanded' => l.navigationExpand,
    'showHidden' => l.hiddenFiles,
    'transferConcurrency' => l.transferConcurrency,
    'snippetsCollapsedByDefault' => l.snippetsCollapsedByDefault,
    _ => d.key,
  };
  final options = switch (d.key) {
    'themeMode' => <Object?, String>{'system': l.themeSystem, 'light': l.themeLight, 'dark': l.themeDark},
    'accent' => <Object?, String>{for (final a in Accent.values) a.name: a.label(l)},
    'interfaceStyle' => <Object?, String>{for (final s in InterfaceStyle.values) s.name: s.label(l)},
    'locale' => <Object?, String>{null: l.themeSystem, 'zh': l.langZh, 'en': l.langEn},
    'cursorShape' => <Object?, String>{'block': l.cursorBlock, 'underline': l.cursorUnderline, 'bar': l.cursorBar},
    'rightClick' => <Object?, String>{'menu': l.rightClickMenu, 'paste': l.paste},
    'aiTextStyle' => <Object?, String>{
      'italicFaint': l.aiTextItalicFaint,
      'italic': l.aiTextItalic,
      'faint': l.aiTextFaint,
      'plain': l.aiTextPlain,
    },
    'aiCompletionSensitivity' => <Object?, String>{
      'low': l.aiReasoningLow,
      'medium': l.aiReasoningMedium,
      'high': l.aiReasoningHigh,
    },
    'hostView' => <Object?, String>{'grid': l.gridView, 'list': l.listView},
    'hostOrder' => <Object?, String>{'name': l.sortName, 'recent': l.sortRecent},
    'filesDock' => <Object?, String>{'left': l.dockLeft, 'right': l.dockRight, 'bottom': l.dockBottom},
    _ => <Object?, String>{},
  };
  return {
    'label': label,
    'schema': d.schema,
    'apply': d.apply.name,
    if (options.isNotEmpty)
      'options': [
        for (final e in options.entries) {'value': e.key, 'label': e.value},
      ],
    if (d.key == 'uiScale') 'description': 'Ratio: 1.25 means 125%.',
    if (d.key.endsWith('Opacity')) 'description': 'Ratio from 0 (transparent) to 1 (opaque).',
    if (const {'connectTimeout', 'keepAlive', 'idleTtl', 'monitorInterval'}.contains(d.key)) 'unit': 'seconds',
    if (const {'monitorWidth', 'navigationWidth', 'fontSize', 'uiFontSize'}.contains(d.key)) 'unit': 'logicalPixels',
  };
}

List<PaletteEntry> settingsPaletteEntries(PaletteContext c) {
  final l = c.l;
  PaletteEntry entry(String title, IconData icon, Map<String, Object?> patch) => PaletteEntry(
    section: PaletteSection.actions,
    title: title,
    icon: icon,
    run: () => c.dispatch('settings.patch', patch),
  );
  final privacyMode = c.ref.read(settingsProvider).privacyMode;
  return [
    PaletteEntry(
      section: PaletteSection.actions,
      title: l.settings,
      icon: AppIcons.settings_outlined,
      run: () async {
        if (!c.context.mounted) return;
        await showSettingsDialog(c.context);
      },
    ),
    entry(
      privacyMode ? l.privacyModeDisable : l.privacyModeEnable,
      privacyMode ? AppIcons.visibility_outlined : AppIcons.visibility_off_outlined,
      {'privacyMode': !privacyMode},
    ),
    entry('${l.theme}: ${l.themeLight}', AppIcons.light_mode_outlined, {'themeMode': 'light'}),
    entry('${l.theme}: ${l.themeDark}', AppIcons.dark_mode_outlined, {'themeMode': 'dark'}),
    entry('${l.theme}: ${l.themeSystem}', AppIcons.brightness_auto_outlined, {'themeMode': 'system'}),
    for (final a in Accent.values) entry('${l.accent}: ${a.label(l)}', AppIcons.palette_outlined, {'accent': a.name}),
  ];
}
