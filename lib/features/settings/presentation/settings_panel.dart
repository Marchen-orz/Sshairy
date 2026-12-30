import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/form_save.dart';
import '../../../design/privacy.dart';
import '../../../design/select.dart';
import '../../../design/style_preview.dart';
import '../../../design/theme.dart';
import '../../../design/theme_names.dart';
import '../../../foundation/app_info.dart';
import '../../../foundation/open_external.dart';
import '../../../foundation/shortcuts.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/data_location.dart';
import '../../../platform/desktop_window.dart';
import '../../../platform/system_fonts.dart';
import '../adapters/data_folder_picker.dart';
import '../adapters/github_mark.dart';
import '../application/star_prompt.dart';
import '../domain/quick_bar.dart';
import '../settings.dart';
import '../domain/background.dart';
import 'background_image.dart';
import 'config_snapshots.dart';
import 'data_folder.dart';
import 'shortcut_field.dart';
import 'update_check.dart';

enum SettingsSectionId {
  appearance,
  terminal,
  workspace,
  shortcuts,
  connection,
  files,
  ai,
  mcp,
  translation,
  sync,
  backup,
  security,
  about,
}

/// A section another feature adds to the panel, such as trust records from connections; settings cannot import
/// those features without a cycle, so the app wires them in.
class SettingsSection {
  const SettingsSection(this.title, this.build, {required this.id, this.icon});

  final SettingsSectionId id;
  final String Function(AppLocalizations l) title;
  final WidgetBuilder build;
  final IconData? icon;
}

final settingsSectionsProvider = Provider<List<SettingsSection>>((_) => const []);

final systemFontsProvider = FutureProvider<List<SystemFont>>((_) => loadSystemFonts());

class _SettingsDialogHandle {
  _SettingsDialogHandle(this.section);

  final panel = GlobalKey<_SettingsPanelState>();
  SettingsSectionId? section;
  late final Future<void> closed;

  void select(SettingsSectionId section) {
    this.section = section;
    panel.currentState?._showSection(section);
  }
}

final _settingsDialogs = Expando<_SettingsDialogHandle>();

Future<void> showSettingsDialog(BuildContext context, {SettingsSectionId? section}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final existing = _settingsDialogs[navigator];
  if (existing != null) {
    if (section != null) existing.select(section);
    return existing.closed;
  }

  final handle = _SettingsDialogHandle(section);
  Future<void> open() async {
    try {
      await showAppDialog<void>(context: context, builder: (_) => _SettingsDialog(handle));
    } finally {
      _settingsDialogs[navigator] = null;
    }
  }

  handle.closed = open();
  _settingsDialogs[navigator] = handle;
  return handle.closed;
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog(this.handle);

  final _SettingsDialogHandle handle;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  bool _saving = false;

  Future<void> _close() async {
    if (_saving) return;
    await widget.handle.panel.currentState?.flush();
    if (mounted && ModalRoute.of(context)?.isCurrent == true) await Navigator.maybePop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => unawaited(_close())},
      child: Focus(
        autofocus: true,
        child: AppDialog(
          width: WorkspaceSize.settingsDialog,
          title: Row(
            children: [
              Expanded(child: Text(AppLocalizations.of(context).settings)),
              IconButton(
                tooltip: AppLocalizations.of(context).close,
                onPressed: _saving ? null : () => unawaited(_close()),
                icon: Icon(AppIcons.close),
              ),
            ],
          ),
          content: SettingsPanel(
            key: widget.handle.panel,
            initialSection: widget.handle.section,
            onSavingChanged: (saving) {
              if (_saving != saving) setState(() => _saving = saving);
            },
          ),
        ),
      ),
    ),
  );
}

/// Resetting into a default another action now uses would store a duplicate map and fail.
bool _canResetShortcut(Map<String, String> overrides, AppShortcutAction action, Set<String> reserved) {
  final fallback = AppShortcuts.resolve(const {}, action);
  return overrides.containsKey(action.name) &&
      fallback != null &&
      !reserved.contains(fallback.encode()) &&
      AppShortcuts.conflict(AppShortcuts.withoutBinding(overrides, action), action, fallback) == null;
}

Set<String> _quickBarShortcuts(QuickBarConfig config) => config.shortcuts.values.toSet();

class SettingsPanel extends ConsumerStatefulWidget {
  const SettingsPanel({super.key, this.onSavingChanged, this.initialSection});

  final ValueChanged<bool>? onSavingChanged;
  final SettingsSectionId? initialSection;

  @override
  ConsumerState<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends ConsumerState<SettingsPanel> {
  final _scroll = ScrollController();
  final _navigationScroll = ScrollController();
  final _saves = FormSaveController();
  final _anchors = <GlobalKey>[];
  final _navigationKeys = <GlobalKey>[];
  List<SettingsSectionId> _sectionIds = const [];
  SettingsSectionId? _requestedSection;
  int _selected = 0, _navigationGeneration = 0;
  int? _navigating;
  bool _syncScheduled = false, _sectionScheduled = false;

  @override
  void initState() {
    super.initState();
    _requestedSection = widget.initialSection;
    _scroll.addListener(_syncSelection);
    _saves.addListener(_saveStateChanged);
  }

  void _saveStateChanged() {
    if (!mounted) return;
    widget.onSavingChanged?.call(_saves.busy);
    setState(() {});
  }

  Future<void> _restoreSnapshot() async {
    final l = AppLocalizations.of(context);
    final stores = ref.read(configStoresProvider);
    final restored = await showAppDialog<int>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ConfigSnapshotDialog([for (final s in stores) (label: s.label(l), file: s.file())]),
    );
    if (restored != null) stores[restored].reset();
  }

  Future<void> _changeDataFolder() async {
    final location = ref.read(dataLocationProvider);
    final chosen = await ref.read(dataFolderPickerProvider)(location.path);
    if (chosen == null || !mounted) return;
    await _confirmDataFolder(chosen);
  }

  /// Shows where the data would go; the move itself runs at the next start (docs/DATA_DIRECTORY.md §3).
  Future<void> _confirmDataFolder(String chosen) async {
    final location = ref.read(dataLocationProvider);
    final target = inspectDataTarget(location, chosen);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => DataFolderDialog(target, chosen: chosen),
    );
    if (confirmed != true || target is! DataTargetOk || !mounted) return;
    requestDataMove(
      location,
      target.path,
      useExisting: target.existing,
      renderer: ref.read(settingsProvider).renderer.name,
    );
    await DesktopWindow.instance.restart();
  }

  void _showSection(SettingsSectionId section) {
    _requestedSection = section;
    _scheduleSection();
  }

  void _scheduleSection() {
    if (_requestedSection == null || _sectionScheduled) return;
    _sectionScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sectionScheduled = false;
      if (!mounted || _requestedSection == null) return;
      final index = _sectionIds.indexOf(_requestedSection!);
      _requestedSection = null;
      if (index >= 0) unawaited(_goTo(index));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  double? _offset(int index) {
    final target = _anchors[index].currentContext?.findRenderObject();
    if (target == null || !target.attached) return null;
    return RenderAbstractViewport.of(target).getOffsetToReveal(target, 0).offset;
  }

  void _select(int index) {
    if (_selected == index) return;
    setState(() => _selected = index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final context = _navigationKeys[index].currentContext;
      if (context != null) {
        Scrollable.ensureVisible(
          context,
          duration: Motion.of(context, Motion.quick),
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      }
    });
  }

  void _syncSelection() {
    if (!mounted || !_scroll.hasClients || !_scroll.position.hasContentDimensions || _navigating != null) return;
    final position = _scroll.position;
    var selected = 0;
    if (position.maxScrollExtent > 0 && position.pixels >= position.maxScrollExtent - Space.xs) {
      selected = _anchors.length - 1;
    } else {
      for (var index = 0; index < _anchors.length; index++) {
        final offset = _offset(index);
        if (offset != null && offset <= position.pixels + Space.lg) selected = index;
      }
    }
    _select(selected);
  }

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      _syncSelection();
    });
  }

  Future<void> _goTo(int index) async {
    if (!_scroll.hasClients) return;
    final offset = _offset(index);
    if (offset == null) return;
    final generation = ++_navigationGeneration;
    _navigating = index;
    _select(index);
    final target = offset.clamp(0.0, _scroll.position.maxScrollExtent);
    final duration = Motion.of(context, Motion.panel);
    if (duration == Duration.zero) {
      _scroll.jumpTo(target);
    } else {
      await _scroll.animateTo(target, duration: duration, curve: Curves.easeOutCubic);
    }
    if (!mounted || generation != _navigationGeneration) return;
    _navigating = null;
    _syncSelection();
  }

  Future<void> flush() async {
    if (!_saves.canSave) return;
    await _saves.save();
    // Let PopScope pick up the cleared saving flag before the dialog tries to close.
    if (mounted) await WidgetsBinding.instance.endOfFrame;
  }

  @override
  void dispose() {
    _scroll.dispose();
    _navigationScroll.dispose();
    _saves.removeListener(_saveStateChanged);
    _saves.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final running = ref.watch(runningRendererProvider);

    Widget choices<T>(T value, Map<T, String> labels, ValueChanged<T> onChanged) => LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth < WorkspaceSize.toolPanel
          ? AppSelect<T>(
              value: value,
              options: [for (final entry in labels.entries) AppOption(entry.key, entry.value)],
              onChanged: onChanged,
            )
          : AppSegmented<T>(segments: labels, selected: value, onChanged: onChanged),
    );

    Widget segmented<T extends Enum>(EnumSetting<T> d, Map<T, String> labels) =>
        choices<T>(settings.get(d), labels, (v) => notifier.set(d, v));

    Widget seconds(IntSetting d, List<int> choices, {bool zeroIsOff = false}) => _Choice<int>(
      value: settings.get(d),
      choices: {...choices, settings.get(d)}.toList()..sort(),
      label: (n) => zeroIsOff && n == 0 ? l.off : l.seconds(n),
      onChanged: (v) => notifier.set(d, v),
    );

    Widget toggle(BoolSetting d) => AppSwitch(value: settings.get(d), onChanged: (v) => notifier.set(d, v));

    Widget slider(DoubleSetting d, {bool percent = false}) => Row(
      children: [
        Expanded(
          child: Slider(
            value: settings.get(d),
            min: d.min,
            max: d.max,
            divisions: ((d.max - d.min) * (percent ? 20 : 1)).round(),
            onChanged: (v) => notifier.set(d, v),
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: Space.xl),
          child: Text(
            percent ? '${(settings.get(d) * 100).round()}%' : '${settings.get(d).round()}',
            textAlign: TextAlign.end,
            softWrap: false,
          ),
        ),
      ],
    );

    final fonts = ref.watch(systemFontsProvider).value ?? const <SystemFont>[];
    Widget font(FontSetting d, {required String fallback, bool monoOnly = false}) {
      final current = settings.get(d);
      final names = {
        for (final f in fonts)
          if (!monoOnly || f.mono) f.name,
        ?current,
      }.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return AppSelect<String?>(
        value: current,
        searchable: true,
        searchHint: l.searchFonts,
        options: [
          AppOption(null, '${l.defaultFont} · $fallback'),
          for (final name in names) AppOption(name, name, style: TextStyle(fontFamily: name)),
        ],
        onChanged: (v) => notifier.set(d, v),
      );
    }

    String? hint(SettingDef<Object?> d) => switch (d.apply) {
      ApplyMode.newSessions => l.appliesNewSessions,
      ApplyMode.nextConnection => l.appliesNextConnection,
      ApplyMode.restart when running != null && running != settings.renderer => l.restartToApply,
      _ => null,
    };

    final extra = ref.watch(settingsSectionsProvider);
    final location = ref.read(dataLocationProvider);
    final quickBarShortcuts = _quickBarShortcuts(settings.get(SettingKeys.quickBar));
    final sections = [
      _Section(SettingsSectionId.appearance, l.appearance, AppIcons.palette_outlined, [
        _Field.stacked(
          l.theme,
          segmented(SettingKeys.themeMode, {
            ThemeMode.system: l.themeSystem,
            ThemeMode.light: l.themeLight,
            ThemeMode.dark: l.themeDark,
          }),
        ),
        _Field.stacked(
          l.interfaceStyle,
          _ChoiceGrid<InterfaceStyle>(
            values: InterfaceStyle.values,
            selected: settings.interfaceStyle,
            label: (s) => s.label(l),
            preview: (s) => StylePreview(s, height: 48),
            onChanged: (s) => notifier.set(SettingKeys.interfaceStyle, s),
          ),
        ),
        _Field.stacked(
          l.accent,
          _ChoiceGrid<Accent>(
            values: Accent.values,
            selected: settings.accent,
            label: (a) => a.label(l),
            preview: (a) => _ThemeMock(a.palette(Theme.of(context).brightness)),
            onChanged: (a) => notifier.set(SettingKeys.accent, a),
          ),
        ),
        _Field.stacked(
          l.language,
          choices<String>(settings.locale ?? '', {
            '': l.themeSystem,
            'zh': l.langZh,
            'en': l.langEn,
          }, (v) => notifier.set(SettingKeys.locale, v.isEmpty ? null : v)),
        ),
        _Field.stacked(l.uiFont, font(SettingKeys.uiFontFamily, fallback: AppFonts.ui ?? AppFonts.cjk.first)),
        _Field.stacked(l.uiFontSize, slider(SettingKeys.uiFontSize)),
        _Field.stacked(
          l.uiScale,
          _Choice<double>(
            value: settings.uiScale,
            choices: {.8, .9, 1.0, 1.1, 1.25, 1.5, settings.uiScale}.toList()..sort(),
            label: (value) => '${(value * 100).round()}%',
            onChanged: (value) => notifier.set(SettingKeys.uiScale, value),
          ),
        ),
        _Field.stacked(
          l.motion,
          segmented(SettingKeys.motion, {
            MotionLevel.off: l.off,
            MotionLevel.light: l.motionLight,
            MotionLevel.full: l.motionFull,
          }),
        ),
        _Field(l.privacyMode, toggle(SettingKeys.privacyMode), hint: l.privacyModeHint),
        _Field.stacked(l.appBackgroundImage, const BackgroundImageControls(slot: BackgroundSlot.app)),
        if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
          _Field.stacked(
            l.renderer,
            segmented(SettingKeys.renderer, {Renderer.impeller: l.rendererPerformance, Renderer.skia: l.rendererLight}),
            hint: settings.renderer == Renderer.impeller ? l.rendererPerformanceHint : l.rendererLightHint,
            warning: hint(SettingKeys.renderer),
            onWarning: DesktopWindow.instance.restart,
          ),
      ]),
      _Section(SettingsSectionId.terminal, l.terminal, AppIcons.terminal_outlined, [
        _Field.stacked(l.terminalBackgroundImage, const BackgroundImageControls(slot: BackgroundSlot.terminal)),
        _Field.stacked(l.terminalFont, font(SettingKeys.terminalFontFamily, fallback: AppFonts.mono, monoOnly: true)),
        _Field.stacked(l.fontSize, slider(SettingKeys.fontSize)),
        _Field.stacked(
          l.cursorShape,
          segmented(SettingKeys.cursorShape, {
            CursorShape.block: l.cursorBlock,
            CursorShape.underline: l.cursorUnderline,
            CursorShape.bar: l.cursorBar,
          }),
        ),
        _Field(
          l.scrollback,
          _Choice<int>(
            value: settings.get(SettingKeys.scrollback),
            choices: {1000, 2000, 5000, 10000, 20000, settings.get(SettingKeys.scrollback)}.toList()..sort(),
            label: (n) => '$n',
            onChanged: (v) => notifier.set(SettingKeys.scrollback, v),
          ),
          hint: hint(SettingKeys.scrollback),
        ),
        _Field(
          l.rightClick,
          segmented(SettingKeys.rightClick, {RightClick.menu: l.rightClickMenu, RightClick.paste: l.paste}),
        ),
        _Field(l.copyOnSelect, toggle(SettingKeys.copyOnSelect)),
        _Field(l.keywordHighlight, toggle(SettingKeys.keywordHighlight)),
        if (settings.get(SettingKeys.keywordHighlight))
          _Field.stacked(
            l.highlightKeywords,
            _WordsField(
              value: settings.get(SettingKeys.highlightKeywords) ?? '',
              hint: l.highlightKeywordsHint,
              onChanged: (v) => notifier.set(SettingKeys.highlightKeywords, v.trim().isEmpty ? null : v.trim()),
            ),
          ),
        _Field(l.confirmPaste, toggle(SettingKeys.confirmPaste)),
        _Field(l.historyGhost, toggle(SettingKeys.historyGhost)),
        _Field(l.persistentHistory, toggle(SettingKeys.persistentHistory)),
        _Field(l.completionPopupDraggable, toggle(SettingKeys.completionPopupDraggable)),
        if (settings.get(SettingKeys.completionPopupDraggable))
          _Field(
            l.completionPopupPosition,
            choices(settings.get(SettingKeys.completionPopupRememberPosition), {
              false: l.completionPopupTemporary,
              true: l.completionPopupSession,
            }, (v) => notifier.set(SettingKeys.completionPopupRememberPosition, v)),
          ),
        _Field.stacked(l.completionPopupOpacity, slider(SettingKeys.completionPopupOpacity, percent: true)),
        _Field(
          l.aiTextStyle,
          segmented(SettingKeys.aiTextStyle, {
            AiTextStyle.italicFaint: l.aiTextItalicFaint,
            AiTextStyle.italic: l.aiTextItalic,
            AiTextStyle.faint: l.aiTextFaint,
            AiTextStyle.plain: l.aiTextPlain,
          }),
        ),
        _Field(
          l.aiTaskSteps,
          _Choice<int>(
            value: settings.get(SettingKeys.aiTaskSteps),
            choices: {5, 12, 20, 30, 50, 100, settings.get(SettingKeys.aiTaskSteps)}.toList()..sort(),
            label: (n) => '$n',
            onChanged: (v) => notifier.set(SettingKeys.aiTaskSteps, v),
          ),
        ),
        _Field(
          l.aiCompletionDelay,
          _Choice<int>(
            value: settings.get(SettingKeys.aiCompletionDelay),
            choices: {300, 500, 800, 1200, 2000, settings.get(SettingKeys.aiCompletionDelay)}.toList()..sort(),
            label: l.milliseconds,
            onChanged: (v) => notifier.set(SettingKeys.aiCompletionDelay, v),
          ),
        ),
      ]),
      _Section(SettingsSectionId.workspace, l.workspaceSection, AppIcons.space_dashboard_outlined, [
        _Field(l.monitor, toggle(SettingKeys.showMonitor)),
        _Field(l.files, toggle(SettingKeys.showFiles)),
        _Field(
          l.filesDock,
          segmented(SettingKeys.filesDock, {
            FilesDock.left: l.dockLeft,
            FilesDock.right: l.dockRight,
            FilesDock.bottom: l.dockBottom,
          }),
        ),
        _Field(l.confirmFileDrop, toggle(SettingKeys.confirmFileDrop)),
        _Field(l.confirmQuit, toggle(SettingKeys.confirmQuit)),
        if (Platform.isWindows) ...[
          _Field(
            l.closeAction,
            segmented(SettingKeys.closeAction, {
              CloseAction.ask: l.closeActionAsk,
              CloseAction.tray: l.closeActionTray,
              CloseAction.quit: l.quit,
            }),
          ),
          _Field(l.autoUpdate, toggle(SettingKeys.autoUpdate)),
        ],
        _Field(
          l.quickBarShow,
          AppSwitch(
            value: settings.get(SettingKeys.quickBar).visible,
            onChanged: (visible) =>
                notifier.set(SettingKeys.quickBar, settings.get(SettingKeys.quickBar).copyWith(visible: visible)),
          ),
        ),
        _Field(l.snippetsCollapsedByDefault, toggle(SettingKeys.snippetsCollapsedByDefault)),
      ]),
      _Section(SettingsSectionId.shortcuts, l.shortcuts, AppIcons.keyboard_outlined, [
        for (final action in AppShortcutAction.values)
          _Field(
            shortcutActionLabel(l, action),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 240,
                  child: ShortcutField(
                    key: ValueKey('shortcut-${action.name}'),
                    action: action,
                    overrides: settings.shortcuts,
                    reserved: {for (final shortcut in quickBarShortcuts) shortcut: l.snippets},
                    onChanged: (binding) => notifier.set(
                      SettingKeys.shortcuts,
                      AppShortcuts.withBinding(settings.shortcuts, action, binding),
                    ),
                  ),
                ),
                const SizedBox(width: Space.xs),
                IconButton(
                  tooltip: l.shortcutReset,
                  onPressed: _canResetShortcut(settings.shortcuts, action, quickBarShortcuts)
                      ? () =>
                            notifier.set(SettingKeys.shortcuts, AppShortcuts.withoutBinding(settings.shortcuts, action))
                      : null,
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(WorkspaceSize.tabHeight),
                    fixedSize: const Size.square(WorkspaceSize.tabHeight),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.standard,
                  ),
                  icon: Icon(AppIcons.restore_rounded, size: 16),
                ),
              ],
            ),
          ),
      ]),
      _Section(SettingsSectionId.connection, l.connection, AppIcons.dns_outlined, [
        _Field(
          l.connectTimeout,
          seconds(SettingKeys.connectTimeout, const [10, 20, 30, 60]),
          hint: hint(SettingKeys.connectTimeout),
        ),
        _Field(
          l.keepAlive,
          seconds(SettingKeys.keepAlive, const [0, 15, 30, 60], zeroIsOff: true),
          hint: hint(SettingKeys.keepAlive),
        ),
        _Field(l.idleTtl, seconds(SettingKeys.idleTtl, const [0, 30, 60, 120, 300], zeroIsOff: true)),
        _Field(l.autoReconnect, toggle(SettingKeys.autoReconnect)),
      ]),
      _Section(SettingsSectionId.files, l.files, AppIcons.folder_outlined, [
        _Field(l.hiddenFiles, toggle(SettingKeys.showHidden)),
        _Field(
          l.transferConcurrency,
          _Choice<int>(
            value: settings.get(SettingKeys.transferConcurrency),
            choices: const [1, 2, 3, 4, 6, 8],
            label: (n) => '$n',
            onChanged: (v) => notifier.set(SettingKeys.transferConcurrency, v),
          ),
        ),
      ]),
      for (final s in extra) _Section(s.id, s.title(l), s.icon ?? AppIcons.tune_outlined, [s.build(context)]),
      _Section(SettingsSectionId.about, l.about, AppIcons.info_outline, [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Space.md),
          child: Row(
            children: [
              const Expanded(
                child: Align(alignment: Alignment.centerLeft, child: BrandLogo()),
              ),
              IconButton(
                key: const ValueKey('about-website'),
                tooltip: l.website,
                icon: Icon(AppIcons.language, size: 18),
                onPressed: () => ref.read(starPromptOpenUrlProvider)(websiteUrl),
              ),
              IconButton(
                key: const ValueKey('about-github'),
                tooltip: 'GitHub',
                icon: GithubMark(color: theme.colorScheme.onSurfaceVariant),
                onPressed: () => ref.read(starPromptOpenUrlProvider)(githubRepositoryUrl),
              ),
            ],
          ),
        ),
        _Field(
          l.version,
          Wrap(
            spacing: Space.md,
            runSpacing: Space.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(appVersion, style: theme.textTheme.bodyMedium),
              const UpdateCheckControl(),
            ],
          ),
        ),
        _Field(
          l.updateRoute,
          segmented(SettingKeys.updateRoute, {
            UpdateRoute.auto: l.updateRouteAuto,
            UpdateRoute.github: 'GitHub',
            UpdateRoute.mirror: l.updateRouteMirror,
          }),
        ),
        _Field(
          l.dataDir,
          Wrap(
            spacing: Space.sm,
            children: [
              if (ref.read(configStoresProvider).isNotEmpty)
                TextButton(onPressed: _restoreSnapshot, child: Text(l.configRestoreSnapshots)),
              TextButton(onPressed: () => openExternal(location.path), child: Text(l.open)),
              if (location.canChange) ...[
                TextButton(onPressed: _changeDataFolder, child: Text(l.dataDirChange)),
                if (!location.isDefault)
                  TextButton(onPressed: () => _confirmDataFolder(location.bootstrap), child: Text(l.dataDirUseDefault)),
              ],
            ],
          ),
          hintWidget: PrivacyRevealText(
            location.path,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            eyeButtonKey: const ValueKey('settings-data-dir-reveal'),
          ),
          warning: switch (location.lastError) {
            null => null,
            final error => dataMoveErrorText(l, error),
          },
        ),
      ]),
    ];
    while (_anchors.length < sections.length) {
      _anchors.add(GlobalKey());
      _navigationKeys.add(GlobalKey());
    }
    if (_anchors.length > sections.length) {
      _anchors.removeRange(sections.length, _anchors.length);
      _navigationKeys.removeRange(sections.length, _navigationKeys.length);
    }
    _sectionIds = [for (final section in sections) section.id];
    _selected = _selected.clamp(0, sections.length - 1);
    _scheduleSection();
    _scheduleSync();
    return FormSaveScope(
      controller: _saves,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < WorkspaceSize.settingsDialog * .7;
          final layered = StyleTokens.of(context).layered;
          return SizedBox(
            height: math.min(WorkspaceSize.settingsHeight, constraints.maxHeight),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: compact ? WorkspaceSize.settingsNavigationCompact : WorkspaceSize.settingsNavigation,
                        child: SingleChildScrollView(
                          key: const ValueKey('settings-navigation'),
                          controller: _navigationScroll,
                          child: Padding(
                            padding: const EdgeInsets.only(right: Space.sm),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var index = 0; index < sections.length; index++)
                                  Padding(
                                    key: _navigationKeys[index],
                                    padding: const EdgeInsets.only(bottom: Space.xs),
                                    child: Semantics(
                                      selected: index == _selected,
                                      inMutuallyExclusiveGroup: true,
                                      child: TweenAnimationBuilder<double>(
                                        tween: Tween(end: index == _selected ? 1 : 0),
                                        duration: Motion.of(context, Motion.normal),
                                        curve: Motion.move,
                                        builder: (context, t, child) => TextButton(
                                          key: ValueKey('settings-tab-$index'),
                                          style: TextButton.styleFrom(
                                            alignment: compact ? Alignment.center : Alignment.centerLeft,
                                            padding: EdgeInsets.symmetric(
                                              horizontal: compact ? Space.sm : Space.md,
                                              vertical: Space.md,
                                            ),
                                            backgroundColor: t == 0 || layered
                                                ? null
                                                : theme.colorScheme.primaryContainer.withValues(
                                                    alpha: theme.colorScheme.primaryContainer.a * t,
                                                  ),
                                            foregroundColor: Color.lerp(
                                              theme.colorScheme.onSurfaceVariant,
                                              layered
                                                  ? theme.colorScheme.primary
                                                  : theme.colorScheme.onPrimaryContainer,
                                              t,
                                            ),
                                            // Cumulus raises the selected category like the navigation rail.
                                            backgroundBuilder: !layered || t == 0
                                                ? null
                                                : (context, states, child) => Stack(
                                                    children: [
                                                      Positioned.fill(
                                                        child: Opacity(
                                                          opacity: t,
                                                          child: const RaisedSurface(radius: Radii.control),
                                                        ),
                                                      ),
                                                      ?child,
                                                    ],
                                                  ),
                                          ),
                                          onPressed: () => _goTo(index),
                                          child: child!,
                                        ),
                                        child: compact
                                            ? Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(sections[index].icon),
                                                  const SizedBox(height: Space.xs),
                                                  Text(sections[index].title, textAlign: TextAlign.center),
                                                ],
                                              )
                                            : Row(
                                                children: [
                                                  Icon(sections[index].icon),
                                                  const SizedBox(width: Space.sm),
                                                  Expanded(child: Text(sections[index].title)),
                                                ],
                                              ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const VerticalDivider(width: Space.lg),
                      Expanded(
                        child: NotificationListener<ScrollMetricsNotification>(
                          onNotification: (_) {
                            _scheduleSync();
                            return false;
                          },
                          child: SingleChildScrollView(
                            key: const ValueKey('settings-content'),
                            controller: _scroll,
                            child: Padding(
                              padding: const EdgeInsets.only(left: Space.sm, top: Space.sm, bottom: Space.lg),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (var index = 0; index < sections.length; index++) ...[
                                    if (index > 0)
                                      const Padding(
                                        padding: EdgeInsets.symmetric(vertical: Space.xl),
                                        child: Divider(height: WorkspaceSize.divider),
                                      ),
                                    KeyedSubtree(key: _anchors[index], child: sections[index]),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.id, this.title, this.icon, this.children);

  final SettingsSectionId id;
  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: Space.lg),
      ...children,
    ],
  );
}

/// A label beside its control, or above it when the control needs the width.
class _Field extends StatelessWidget {
  const _Field(this.label, this.child, {this.hint, this.hintWidget, this.warning}) : stacked = false, onWarning = null;
  const _Field.stacked(this.label, this.child, {this.hint, this.warning, this.onWarning})
    : stacked = true,
      hintWidget = null;

  final String label;
  final Widget child;
  final String? hint;
  final Widget? hintWidget;

  /// Shown after [hint] in the error colour; a link when [onWarning] is set.
  final String? warning;
  final VoidCallback? onWarning;
  final bool stacked;

  static const _labelMin = 112.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final warningStyle = TextStyle(color: theme.colorScheme.error);
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label),
        ?hintWidget,
        if (hint != null || warning != null)
          Text.rich(
            TextSpan(
              text: hint,
              children: [
                if (warning != null && hint != null) TextSpan(text: ' · ', style: warningStyle),
                if (warning != null)
                  onWarning == null
                      ? TextSpan(text: warning, style: warningStyle)
                      : WidgetSpan(
                          alignment: PlaceholderAlignment.baseline,
                          baseline: TextBaseline.alphabetic,
                          child: Semantics(
                            button: true,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: onWarning,
                                child: Text(
                                  warning!,
                                  style: theme.textTheme.bodySmall?.merge(
                                    warningStyle.copyWith(
                                      decoration: TextDecoration.underline,
                                      decorationColor: theme.colorScheme.error,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
              ],
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => Padding(
        padding: const EdgeInsets.only(bottom: Space.md),
        child: stacked || constraints.maxWidth < WorkspaceSize.toolPanel
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  text,
                  const SizedBox(height: Space.sm),
                  child,
                ],
              )
            : Row(
                children: [
                  Expanded(child: text),
                  const SizedBox(width: Space.md),
                  // Bounded so choices fall back to a dropdown and wraps wrap when a large scale leaves little room.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: math.max(0, constraints.maxWidth - Space.md - _labelMin)),
                    child: child,
                  ),
                ],
              ),
      ),
    );
  }
}

/// Saved when it loses focus or Enter is pressed, not on every key.
class _WordsField extends StatefulWidget {
  const _WordsField({required this.value, required this.hint, required this.onChanged});

  final String value, hint;
  final ValueChanged<String> onChanged;

  @override
  State<_WordsField> createState() => _WordsFieldState();
}

class _WordsFieldState extends State<_WordsField> {
  late final _text = TextEditingController(text: widget.value);
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void didUpdateWidget(_WordsField old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus && widget.value != _text.text) _text.text = widget.value;
  }

  void _commit() {
    if (_text.text.trim() != widget.value) widget.onChanged(_text.text);
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: _text,
    focusNode: _focus,
    maxLength: SettingKeys.highlightKeywords.maxLength,
    decoration: InputDecoration(hintText: widget.hint, counterText: ''),
    onSubmitted: (_) => _commit(),
  );
}

class _Choice<T> extends StatelessWidget {
  const _Choice({required this.value, required this.choices, required this.label, required this.onChanged});

  final T value;
  final List<T> choices;
  final String Function(T) label;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) => AppSelect<T>(
    width: 132,
    value: value,
    options: [for (final c in choices) AppOption(c, label(c))],
    onChanged: onChanged,
  );
}

/// Choices as a grid of previews (three columns, two when narrow); rows share a height so cards line up when a
/// long name wraps.
class _ChoiceGrid<T> extends StatelessWidget {
  const _ChoiceGrid({
    required this.values,
    required this.selected,
    required this.label,
    required this.preview,
    required this.onChanged,
  });

  final List<T> values;
  final T selected;
  final String Function(T) label;
  final Widget Function(T) preview;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth < WorkspaceSize.toolPanel ? 2 : 3;
      final cards = [
        for (final v in values)
          _ChoiceCard(label: label(v), preview: preview(v), selected: v == selected, onTap: () => onChanged(v)),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < cards.length; i += columns) ...[
            if (i > 0) const SizedBox(height: Space.sm),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var j = i; j < i + columns; j++) ...[
                    if (j > i) const SizedBox(width: Space.sm),
                    Expanded(child: j < cards.length ? cards[j] : const SizedBox.shrink()),
                  ],
                ],
              ),
            ),
          ],
        ],
      );
    },
  );
}

class _ChoiceCard extends StatefulWidget {
  const _ChoiceCard({required this.label, required this.preview, required this.selected, required this.onTap});

  final String label;
  final Widget preview;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ChoiceCard> createState() => _ChoiceCardState();
}

class _ChoiceCardState extends State<_ChoiceCard> {
  var _hovered = false, _focused = false;

  /// Flat with an outline in Clear; raised in Cumulus, lifting on hover. Selection draws the accent ring in both.
  Widget _surface(BuildContext context, Widget child) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = StyleTokens.of(context);
    final selected = widget.selected;
    final border = BoxDecoration(
      borderRadius: BorderRadius.circular(tokens.glassRadius(Radii.card)),
      border: Border.all(
        color: selected
            ? scheme.primary
            : _hovered
            ? scheme.outline
            : scheme.outlineVariant,
        width: selected ? 2 : 1,
      ),
    );
    if (tokens.layered) {
      return Container(
        foregroundDecoration: selected ? border : null,
        child: RaisedSurface(
          radius: Radii.card,
          lift: _hovered ? 1.8 : 1,
          padding: const EdgeInsets.all(Space.sm - 1),
          child: child,
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(Space.sm),
      decoration: BoxDecoration(color: scheme.surface, borderRadius: BorderRadius.circular(Radii.card)),
      foregroundDecoration: border,
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = widget.label;
    final selected = widget.selected;
    return Semantics(
      label: label,
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      onTap: widget.onTap,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap())},
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: ExcludeSemantics(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(Radii.card + 2),
                border: Border.all(color: _focused ? scheme.primary : Colors.transparent, width: 2),
              ),
              child: _surface(
                context,
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    widget.preview,
                    const SizedBox(height: Space.sm),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface),
                          ),
                        ),
                        const SizedBox(width: Space.xs),
                        SizedBox.square(
                          dimension: 16,
                          child: selected
                              ? DecoratedBox(
                                  decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
                                  child: Icon(AppIcons.check_rounded, size: 12, color: scheme.onPrimary),
                                )
                              : null,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A miniature of the shell in [p]: sidebar, title line, and a panel with text lines and a primary button.
class _ThemeMock extends StatelessWidget {
  const _ThemeMock(this.p);

  final BrandPalette p;

  @override
  Widget build(BuildContext context) {
    Widget bar(Color color, double width, [double height = 3]) => Container(
      width: width,
      height: height,
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(height / 2)),
    );
    return Container(
      height: 48,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.background,
        borderRadius: BorderRadius.circular(Radii.control - 2),
        border: Border.all(color: p.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            width: 24,
            padding: const EdgeInsets.all(6),
            color: p.sidebar,
            child: Column(
              children: [
                Container(
                  width: 12,
                  height: 12,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: p.selection, borderRadius: BorderRadius.circular(3)),
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(color: p.accent, shape: BoxShape.circle),
                  ),
                ),
                const SizedBox(height: Space.xs),
                bar(p.textSecondary, 12),
                const SizedBox(height: Space.xs),
                bar(p.textSecondary, 12),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  bar(p.text, 32, 4),
                  const SizedBox(height: Space.xs),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: p.borderSubtle),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [bar(p.textSecondary, 26), const SizedBox(height: 3), bar(p.textSecondary, 16)],
                            ),
                          ),
                          Container(
                            width: 14,
                            height: 8,
                            decoration: BoxDecoration(color: p.primary, borderRadius: BorderRadius.circular(4)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
