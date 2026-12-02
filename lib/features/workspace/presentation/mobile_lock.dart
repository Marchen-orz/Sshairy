import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/brand.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../../../platform/mobile_platform.dart';
import '../../settings/api.dart';

/// Biometric app lock. It wraps the app's navigator, so the lock screen also covers pushed pages such as the terminal.
class MobileLockGate extends ConsumerStatefulWidget {
  const MobileLockGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<MobileLockGate> createState() => _MobileLockGateState();
}

class _MobileLockGateState extends ConsumerState<MobileLockGate> with WidgetsBindingObserver {
  var _locked = false;
  var _authenticating = false;
  var _pausedForLock = false;

  bool get _enabled => isMobilePlatform && ref.read(settingsProvider).get(SettingKeys.mobileBiometricLock);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_enabled) {
      _locked = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _authenticate());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_enabled) return;
    if (state == AppLifecycleState.paused) {
      _pausedForLock = true;
    } else if (state == AppLifecycleState.resumed && _pausedForLock) {
      _pausedForLock = false;
      if (!_locked) {
        setState(() => _locked = true);
        unawaited(_authenticate());
      }
    }
  }

  Future<void> _authenticate() async {
    if (_authenticating || !mounted) return;
    _authenticating = true;
    try {
      final l = AppLocalizations.of(context);
      final ok = await MobilePlatform.authenticateBiometric(title: l.mobileUnlockPrompt);
      if (mounted && ok) {
        setState(() => _locked = false);
      }
    } finally {
      _authenticating = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final palette = BrandPalette.of(context);
    return Stack(
      children: [
        // Focus leaves the covered pages, so the keyboard closes and keys cannot reach a terminal underneath.
        ExcludeFocus(excluding: _locked, child: widget.child),
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !_locked,
            child: AnimatedSwitcher(
              duration: Motion.overlay(context, Motion.normal),
              switchInCurve: Motion.enter,
              switchOutCurve: Motion.exit,
              child: !_locked
                  ? const SizedBox.shrink()
                  : Material(
                      key: const ValueKey('mobile-lock-overlay'),
                      color: palette.background,
                      child: SafeArea(
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(Space.xl),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const BrandIllustration(pose: BrandPose.security, size: 132),
                                const SizedBox(height: Space.lg),
                                Text(l.mobileUnlockPrompt, style: Theme.of(context).textTheme.titleMedium),
                                const SizedBox(height: Space.lg),
                                FilledButton.icon(
                                  style: FilledButton.styleFrom(minimumSize: const Size(180, 48)),
                                  onPressed: _authenticate,
                                  icon: const Icon(Icons.fingerprint_rounded),
                                  label: Text(l.mobileUnlockAction),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ],
    );
  }
}
