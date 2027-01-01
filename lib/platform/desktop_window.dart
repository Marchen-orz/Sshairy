import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

class DesktopWindowState {
  const DesktopWindowState({
    this.supported = false,
    this.customChrome = true,
    this.maximized = false,
    this.active = true,
    this.maximizeHovered = false,
    this.leadingInset = 0,
  });

  final bool supported, customChrome, maximized, active, maximizeHovered;

  /// Room the native window buttons take at the leading end of the top bar: the macOS traffic lights, else 0.
  final double leadingInset;
}

/// Native desktop operations; the runner reports whether Flutter draws the window buttons.
class DesktopWindow extends ValueNotifier<DesktopWindowState> {
  DesktopWindow({
    MethodChannel? channel,
    bool? windows,
    TargetPlatform? platform,
    Future<AppExitResponse> Function(AppExitType)? exitApplication,
  }) : _channel = channel ?? const MethodChannel('sshairy/window'),
       isMacOS = !kIsWeb && (platform ?? defaultTargetPlatform) == TargetPlatform.macOS,
       _traySupported = windows ?? (!kIsWeb && (platform ?? defaultTargetPlatform) == TargetPlatform.windows),
       _exitApplication = exitApplication ?? ServicesBinding.instance.exitApplication,
       _desktop =
           windows ??
           (!kIsWeb &&
               const {
                 TargetPlatform.windows,
                 TargetPlatform.macOS,
                 TargetPlatform.linux,
               }.contains(platform ?? defaultTargetPlatform)),
       super(const DesktopWindowState());

  static final instance = DesktopWindow();

  final MethodChannel _channel;
  final bool isMacOS;
  final bool _traySupported;
  final Future<AppExitResponse> Function(AppExitType) _exitApplication;
  final bool _desktop;
  Future<void>? _initializing;
  ({String theme, bool dark})? _brandIcon;

  /// Only the Windows runner has a notification-area tray icon.
  bool get supportsTray => _traySupported;

  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    if (!_desktop) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'state') _update(call.arguments);
      // Alt+F4, the taskbar and the system menu take the same confirmed path as the close button.
      if (call.method == 'closeRequested') await close();
      if (call.method == 'trayQuit') await quit();
    });
    try {
      _update(await _channel.invokeMethod<Object?>('initialize'));
    } on MissingPluginException {
      // Widget tests and runners without this channel keep their existing window frame.
    }
  }

  void _update(Object? message) {
    if (message is! Map) return;
    value = DesktopWindowState(
      supported: true,
      customChrome: message['customChrome'] != false,
      maximized: message['maximized'] == true,
      active: message['active'] != false,
      maximizeHovered: message['maximizeHovered'] == true,
      leadingInset: switch (message['leadingInset']) {
        final num inset when inset.isFinite && inset > 0 => inset.toDouble(),
        _ => 0,
      },
    );
  }

  Future<void> _invoke(String method, [Object? arguments]) async {
    if (value.supported) await _channel.invokeMethod<void>(method, arguments);
  }

  Future<void> setMenuTitles(Map<String, String> titles) => _invoke('menuTitles', titles);

  Future<void> minimize() => _invoke('minimize');
  Future<void> toggleMaximize() => _invoke('toggleMaximize');
  Future<void> beginDrag() => _invoke('drag');
  Future<void> showSystemMenu() => _invoke('systemMenu');

  /// Quit hides the window before slow cleanup and shows it again only if cleanup needs a decision. Showing also
  /// restores a minimized window and raises it above others, so a dialog is never left waiting out of sight.
  Future<void> hide() async {
    // Release Windows foreground lock while the window is still active so a restarted copy or installer can surface.
    if ((_relaunch || _installing) && _traySupported) await allowForeground();
    await _invoke('hide');
  }

  Future<void> show() => _invoke('show');

  /// Hides the window into the Windows notification area; returns false when the runner cannot show a tray icon.
  Future<bool> hideToTray({required String showLabel, required String quitLabel}) async {
    if (!_traySupported || !value.supported) return false;
    try {
      await _channel.invokeMethod<void>('hideToTray', {'show': showLabel, 'quit': quitLabel});
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Temporarily keeps the desktop window above other non-topmost windows while an urgent confirmation dialog is open.
  Future<void> setAlwaysOnTop(bool on) async {
    try {
      await _invoke('alwaysOnTop', on);
    } on MissingPluginException {
      // Older runners or tests without alwaysOnTop fall back to show().
    }
  }

  /// Hands Windows foreground permission to [ownerPid], or to any launched process when omitted.
  Future<void> allowForeground([int? ownerPid]) async {
    try {
      await _invoke('allowForeground', ownerPid);
    } on MissingPluginException {
      // Older runners or tests without allowForeground still continue cleanly.
    }
  }

  /// Physical client coordinates let Windows identify the native maximize button for its Snap menu.
  Future<void> setMaximizeRect(Rect? bounds, double pixelRatio) => _invoke(
    'maximizeRect',
    bounds == null
        ? null
        : [bounds.left * pixelRatio, bounds.top * pixelRatio, bounds.right * pixelRatio, bounds.bottom * pixelRatio],
  );

  /// Switches the running window's title-bar and taskbar icon to the one for [theme] (the persisted accent name) and
  /// brightness. A repeat of the current icon is not sent again; a rejected icon is dropped and may be retried.
  Future<void> setBrandIcon(String theme, {required bool dark}) async {
    final icon = (theme: theme, dark: dark);
    if (!value.supported || icon == _brandIcon) return;
    _brandIcon = icon;
    try {
      await _channel.invokeMethod<void>('brandIcon', {'theme': theme, 'dark': dark});
    } on PlatformException {
      if (_brandIcon == icon) _brandIcon = null;
    }
  }

  /// Uses the same cancelable application-exit request as Alt+F4 and the native close menu.
  Future<AppExitResponse> close() => _exitApplication(AppExitType.cancelable);

  var _relaunch = false;
  var _installing = false;
  var _directQuit = false;

  /// True while the current exit request came from an explicit quit, restart or installer rather than the close button.
  bool get isDirectQuit => _directQuit || _relaunch;

  /// Runs once everything is saved, right before exit. It gets whether a relaunch was asked for and returns true
  /// when it has already started the app again.
  Future<bool> Function(bool relaunch)? beforeExit;

  /// Releases the single-instance lock right before starting a replacement copy so it never races the exiting process.
  Future<void> Function()? releaseSingleInstance;

  /// Restores the window from the tray and quits through the confirmed path, bypassing the close-button action.
  Future<AppExitResponse> quit() async {
    await show();
    _directQuit = true;
    final AppExitResponse decision;
    try {
      decision = await WidgetsBinding.instance.handleRequestAppExit();
    } finally {
      _directQuit = false;
    }
    if (decision == AppExitResponse.cancel) return AppExitResponse.cancel;
    return _exitApplication(AppExitType.required);
  }

  /// Closes through the same confirmed path and starts the app again once that close has drained.
  Future<void> restart() async {
    _relaunch = true;
    _directQuit = true;
    final AppExitResponse decision;
    try {
      // On Windows a cancelable System.exitApplication returns before the close observers decide.
      decision = await WidgetsBinding.instance.handleRequestAppExit();
    } finally {
      _directQuit = false;
    }
    if (decision == AppExitResponse.cancel) {
      _relaunch = false;
      return;
    }
    await _exitApplication(AppExitType.required);
  }

  /// Gets the real quit decision before handing the package to the OS.
  Future<void> installAndQuit(String path) async {
    if (!_desktop) return;
    final installer = File(path).absolute;
    if (!await installer.exists()) throw FileSystemException('Update package unavailable', path);
    // On Windows a cancelable System.exitApplication returns before the close observers decide.
    _directQuit = true;
    _installing = true;
    final AppExitResponse decision;
    try {
      decision = await WidgetsBinding.instance.handleRequestAppExit();
    } finally {
      _directQuit = false;
    }
    if (decision == AppExitResponse.cancel) {
      _installing = false;
      return;
    }
    try {
      await _startInstaller(installer);
    } on Object {
      _installing = false;
      await show();
      rethrow;
    }
    _installing = false;
    await _exitApplication(AppExitType.required);
  }

  /// Called by the close path after everything is saved and released, right before the process exits.
  Future<void> relaunchIfRequested() async {
    if (!_desktop) return;
    final relaunch = _relaunch;
    _relaunch = false;
    try {
      await releaseSingleInstance?.call();
    } on Object {
      // The OS releases the handle as soon as this process exits.
    }
    // A staged update replaces the files first and starts the new version itself when it is asked to relaunch.
    if (await beforeExit?.call(relaunch) ?? false) return;
    if (relaunch) {
      try {
        final process = await Process.start(
          Platform.resolvedExecutable,
          const ['--relaunch'],
          mode: ProcessStartMode.detached,
        );
        if (_traySupported) await allowForeground(process.pid);
      } on ProcessException {
        // The close still goes ahead; the user can start the app again by hand.
      }
    }
  }

  Future<void> _startInstaller(File installer) async {
    final path = installer.path;
    if (Platform.isWindows) {
      final process = await Process.start(
        Platform.resolvedExecutable,
        ['--finish-update', '$pid', path],
        workingDirectory: installer.parent.path,
        mode: ProcessStartMode.detached,
      );
      await allowForeground(process.pid);
    } else if (Platform.isMacOS) {
      await Process.start('open', [path], mode: ProcessStartMode.detached);
    } else if (Platform.isLinux) {
      // Downloads arrive without the executable bit; xdg-open would only show the archive.
      if (path.toLowerCase().endsWith('.appimage')) {
        await Process.run('chmod', ['+x', path]);
      }
      await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}
