import 'package:flutter/material.dart';

import '../../../design/dialog.dart';
import '../../../design/privacy.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../domain/protocol.dart';

String linkErrorText(AppLocalizations l, LinkErrorKind kind) => switch (kind) {
  LinkErrorKind.invalidPairingCode => l.linkErrorCode,
  LinkErrorKind.pairingExpired => l.linkErrorExpired,
  LinkErrorKind.peerRevoked => l.linkErrorRevoked,
  LinkErrorKind.authFailed || LinkErrorKind.permissionDenied => l.linkErrorAuth,
  _ => l.linkErrorNetwork,
};

/// Asks for the code a discovered computer is showing.
class DiscoveredPairDialog extends StatefulWidget {
  const DiscoveredPairDialog({super.key, required this.desktop});

  final DiscoveredDesktop desktop;

  @override
  State<DiscoveredPairDialog> createState() => _DiscoveredPairDialogState();
}

class _DiscoveredPairDialogState extends State<DiscoveredPairDialog> {
  final _code = TextEditingController();

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  String get _normalized => _code.text.replaceAll(RegExp(r'\s+'), '');

  void _submit() {
    final code = _normalized;
    if (code.length < 6) return;
    Navigator.of(context).pop(code);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final canSubmit = _normalized.length >= 6;
    return AnimatedPadding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      duration: Motion.overlay(context, Motion.quick),
      child: AppDialog(
        icon: Icon(AppIcons.desktop_windows_outlined, color: scheme.primary),
        title: Text(widget.desktop.name, overflow: TextOverflow.ellipsis),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              PrivacyScope.mask(context, '${widget.desktop.address}:${widget.desktop.port}'),
              style: mono(context, Theme.of(context).textTheme.bodySmall),
            ),
            const SizedBox(height: Space.md),
            TextField(
              key: const ValueKey('link-discovered-code-input'),
              controller: _code,
              autofocus: true,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(labelText: l.linkPairingCode, isDense: true),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(l.cancel)),
          FilledButton(
            key: const ValueKey('link-discovered-pair-confirm'),
            onPressed: canSubmit ? _submit : null,
            child: Text(l.linkPairNow),
          ),
        ],
      ),
    );
  }
}
