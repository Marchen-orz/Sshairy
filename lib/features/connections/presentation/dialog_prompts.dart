import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/privacy.dart';
import '../../../design/select.dart';
import '../../../design/theme.dart';
import '../../../foundation/secret.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/file_drop.dart';
import '../../../platform/local_paths.dart';
import '../../credentials/api.dart';
import '../../hosts/api.dart' show pasteKey;
import '../adapters/known_hosts_file.dart';
import '../domain/known_keys.dart';
import '../domain/prompts.dart';

class DialogPrompts implements ConnectPrompts, AuthRetryPrompts {
  DialogPrompts(this.context);
  final BuildContext context;

  @override
  Future<TrustChoice> hostKey(HostKeyPrompt p) async {
    // The tab may have been closed while the attempt was still running.
    if (!context.mounted) return TrustChoice.reject;
    final l = AppLocalizations.of(context);
    final changed = p.check is KeyChanged;
    final monoStyle = mono(context, TextStyle(color: Theme.of(context).colorScheme.onSurface));
    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: Space.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.bodySmall),
          SelectableText(value, style: monoStyle),
        ],
      ),
    );
    final choice = await showAppDialog<TrustChoice>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AppDialog(
        width: 528,
        title: Text(changed ? l.hostKeyChanged : l.hostKeyUnknown),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PrivacyRevealText(
                '${p.endpoint} · ${p.type}',
                style: monoStyle,
                selectable: true,
                eyeButtonKey: const ValueKey('host-key-reveal'),
              ),
              if (p.check case KeyChanged(:final saved)) ...[
                row(l.previousKey, saved),
                row(l.currentKey, p.fingerprint),
                const SizedBox(height: Space.md),
                Text(l.hostKeyChangedWarning, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ] else ...[
                row('SHA256', p.fingerprint.replaceFirst('SHA256:', '')),
                if (p.check case KeyUnknown(:final others) when others.isNotEmpty)
                  for (final e in others.entries) row('${l.previousKey} · ${e.key}', e.value),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, TrustChoice.reject), child: Text(l.cancel)),
          if (!changed) TextButton(onPressed: () => Navigator.pop(context, TrustChoice.once), child: Text(l.trustOnce)),
          changed
              ? TextButton(
                  style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                  onPressed: () => Navigator.pop(context, TrustChoice.save),
                  child: Text(l.replaceKey),
                )
              : FilledButton(
                  autofocus: true,
                  onPressed: () => Navigator.pop(context, TrustChoice.save),
                  child: Text(l.trustSave),
                ),
        ],
      ),
    );
    return choice ?? TrustChoice.reject;
  }

  @override
  Future<SecretAnswer?> secret(SecretRequest r) async {
    if (!context.mounted) return null;
    return showAppDialog<SecretAnswer>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _SecretDialog(request: r),
    );
  }

  @override
  Future<AuthRetryAnswer?> retryAuth(AuthRetryRequest r) async {
    if (!context.mounted) return null;
    return showAppDialog<AuthRetryAnswer>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _AuthRetryDialog(request: r),
    );
  }
}

class _SecretDialog extends StatefulWidget {
  const _SecretDialog({required this.request});
  final SecretRequest request;

  @override
  State<_SecretDialog> createState() => _SecretDialogState();
}

class _SecretDialogState extends State<_SecretDialog> {
  final _input = TextEditingController();
  var _remember = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final l = AppLocalizations.of(context);
    final label = switch (r.kind) {
      SecretKind.password => l.password,
      SecretKind.proxyPassword => l.proxyPassword,
      SecretKind.passphrase => l.passphrase,
      SecretKind.challenge => r.text,
    };
    void submit() => Navigator.pop(context, SecretAnswer(Secret(_input.text), remember: _remember));
    return AppDialog(
      width: 408,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (r.target.isNotEmpty) ...[
              PrivacyRevealText(r.target, selectable: true, eyeButtonKey: const ValueKey('secret-target-reveal')),
              const SizedBox(height: Space.md),
            ],
            TextField(
              controller: _input,
              autofocus: true,
              obscureText: !r.echo,
              decoration: InputDecoration(labelText: label),
              onSubmitted: (_) => submit(),
            ),
            if (r.canRemember)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: AppToggleRow(
                  checkbox: true,
                  value: _remember,
                  onChanged: (v) => setState(() => _remember = v),
                  title: l.remember,
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: submit, child: Text(l.connect)),
      ],
    );
  }
}

class _AuthRetryDialog extends StatefulWidget {
  const _AuthRetryDialog({required this.request});
  final AuthRetryRequest request;

  @override
  State<_AuthRetryDialog> createState() => _AuthRetryDialogState();
}

class _AuthRetryDialogState extends State<_AuthRetryDialog> {
  final _password = TextEditingController();
  late final _keyPath = TextEditingController(text: widget.request.keyPath ?? '');
  late AuthRetryMethod _method = widget.request.method;
  late String? _keyId = widget.request.keyId;
  var _showPassword = false;
  var _remember = false;

  bool get _usesKey => _method == AuthRetryMethod.key || _method == AuthRetryMethod.keyPassword;
  bool get _usesPassword => _method == AuthRetryMethod.password || _method == AuthRetryMethod.keyPassword;

  List<SshKey> _availableKeys(BuildContext context) {
    try {
      return ProviderScope.containerOf(context, listen: false).read(keysProvider);
    } on Object {
      return const [];
    }
  }

  @override
  void dispose() {
    _password.clear();
    _password.dispose();
    _keyPath.dispose();
    super.dispose();
  }

  Future<void> _pasteKey([String? text]) async {
    final key = await pasteKey(context, text);
    if (key != null && mounted) setState(() => _keyId = key.id);
  }

  /// A key pasted where its path belongs is imported: host data must not hold it.
  void _pathChanged(String text) {
    if (holdsPrivateKey(text)) {
      _keyPath.clear();
      _pasteKey(text);
    }
    setState(() {});
  }

  void _submit() {
    final cleanedKeyPath = unquoteWindowsPath(_keyPath.text.trim());
    if (_usesKey && _keyId == null && cleanedKeyPath.isEmpty) return;
    Navigator.pop(
      context,
      AuthRetryAnswer(
        method: _method,
        password: _usesPassword ? Secret(_password.text) : null,
        keyId: _usesKey ? _keyId : null,
        keyPath: _usesKey && _keyId == null ? cleanedKeyPath : null,
        remember: widget.request.canRemember && _remember,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final keys = _availableKeys(context);
    if (_keyId != null && keys.every((k) => k.id != _keyId)) _keyId = null;
    final needsKeyPath = _usesKey && _keyId == null && unquoteWindowsPath(_keyPath.text.trim()).isEmpty;
    return AppDialog(
      width: 420,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (r.target.isNotEmpty) ...[
              PrivacyRevealText(r.target, selectable: true, eyeButtonKey: const ValueKey('auth-retry-target-reveal')),
              const SizedBox(height: Space.sm),
            ],
            Text(
              l.authRetryHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
            ),
            const SizedBox(height: Space.md),
            AppSelect<AuthRetryMethod>(
              key: const ValueKey('auth-retry-method'),
              value: _method,
              label: l.authMethod,
              options: [
                AppOption(AuthRetryMethod.password, l.password),
                AppOption(AuthRetryMethod.key, l.privateKey),
                AppOption(AuthRetryMethod.keyPassword, l.keyThenPassword),
                AppOption(AuthRetryMethod.agent, l.sshAgent),
              ],
              onChanged: (v) => setState(() => _method = v),
            ),
            if (_usesKey) ...[
              const SizedBox(height: Space.md),
              FileDropZone(
                preview: true,
                onDrop: (paths, _) => setState(() {
                  _keyId = null;
                  _keyPath.text = paths.first;
                }),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppSelect<String?>(
                      key: const ValueKey('auth-retry-key'),
                      value: _keyId,
                      label: l.privateKey,
                      options: [
                        for (final k in keys) AppOption(k.id, '${k.label} · ${k.algorithm}'),
                        AppOption(null, l.keyFile),
                      ],
                      onChanged: (v) => setState(() => _keyId = v),
                    ),
                    if (_keyId == null) ...[
                      const SizedBox(height: Space.md),
                      PrivacyTextFormField(
                        key: const ValueKey('auth-retry-key-path'),
                        controller: _keyPath,
                        suffixButtons: 2,
                        onChanged: _pathChanged,
                        decoration: InputDecoration(
                          labelText: l.keySource,
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: l.pasteKey,
                                onPressed: _pasteKey,
                                icon: Icon(AppIcons.content_paste_outlined, size: 18),
                              ),
                              IconButton(
                                tooltip: l.chooseFile,
                                onPressed: () async {
                                  final picked = await pickAuthKeyFile();
                                  if (picked != null && mounted) setState(() => _keyPath.text = picked);
                                },
                                icon: Icon(AppIcons.folder_open_outlined, size: 18),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (_usesPassword) ...[
              const SizedBox(height: Space.md),
              TextField(
                key: const ValueKey('auth-retry-password'),
                controller: _password,
                autofocus: true,
                obscureText: !_showPassword,
                obscuringCharacter: '•',
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: l.password,
                  suffixIcon: IconButton(
                    tooltip: _showPassword ? l.hidePassword : l.showPassword,
                    onPressed: () => setState(() => _showPassword = !_showPassword),
                    icon: Icon(
                      _showPassword ? AppIcons.visibility_off_outlined : AppIcons.visibility_outlined,
                      size: 18,
                    ),
                  ),
                ),
                onSubmitted: (_) => _submit(),
              ),
            ],
            if (r.canRemember)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: AppToggleRow(
                  key: const ValueKey('auth-retry-remember'),
                  checkbox: true,
                  value: _remember,
                  onChanged: (v) => setState(() => _remember = v),
                  title: l.remember,
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: needsKeyPath ? null : _submit, child: Text(l.connect)),
      ],
    );
  }
}
