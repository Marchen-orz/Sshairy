import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/menu.dart';
import '../../../design/privacy.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../application/sync_local.dart';
import '../application/sync_service.dart';
import '../domain/sync_content.dart';
import '../domain/webdav_config.dart';
import 'sync_categories.dart';

String syncFailureText(AppLocalizations l, SyncFailure failure) => switch (failure) {
  SyncFailure.passphrase => l.syncErrPassphrase,
  SyncFailure.wrongPassphrase => l.syncErrWrongPassphrase,
  SyncFailure.vaultChanged => l.syncErrVaultChanged,
  SyncFailure.unsupportedFormat => l.syncErrUnsupportedFormat,
  SyncFailure.damaged => l.syncErrDamaged,
  SyncFailure.localInvalid => l.syncErrLocalInvalid,
  SyncFailure.localWrite => l.syncErrLocalWrite,
  SyncFailure.conflicts => l.syncErrConflicts,
  SyncFailure.busy => l.syncErrBusy,
  SyncFailure.auth => l.syncErrAuth,
  SyncFailure.certificate => l.syncErrCertificate,
  SyncFailure.network => l.syncErrNetwork,
  SyncFailure.timeout => l.syncErrTimeout,
  SyncFailure.tooLarge => l.syncErrTooLarge,
  SyncFailure.readOnly => l.syncReadOnly,
  SyncFailure.backupExists => l.backupExists,
  SyncFailure.restoreLocalWrite => l.syncRestoreLocalWrite,
  SyncFailure.server => l.syncErrServer,
};

String syncErrorText(AppLocalizations l, SyncError error) => error.section == null
    ? syncFailureText(l, error.failure)
    : '${syncSectionName(l, error.section!)}: ${syncFailureText(l, error.failure)}';

String syncSectionName(AppLocalizations l, SyncSection section) => switch (section) {
  SyncSection.keys => l.syncSectionKeys,
  SyncSection.groups => l.syncSectionGroups,
  SyncSection.identities => l.syncSectionIdentities,
  SyncSection.hosts => l.syncSectionHosts,
  SyncSection.defaults => l.syncSectionDefaults,
  SyncSection.snippets => l.syncSectionSnippets,
  SyncSection.forwards => l.syncSectionForwards,
  SyncSection.bookmarks => l.syncSectionBookmarks,
  SyncSection.knownHosts => l.syncSectionKnownHosts,
  SyncSection.settings => l.syncSectionSettings,
  SyncSection.ai => l.syncSectionAi,
  SyncSection.credentials => l.syncSectionCredentials,
  SyncSection.localTerminals => l.syncCategoryLocal,
  SyncSection.localBookmarks => l.syncLocalBookmarks,
  SyncSection.translation => l.translationService,
};

IconData _sectionIcon(SyncSection section) => switch (section) {
  SyncSection.keys => AppIcons.key_outlined,
  SyncSection.groups => AppIcons.folder_outlined,
  SyncSection.identities => AppIcons.badge_outlined,
  SyncSection.hosts => AppIcons.dns_outlined,
  SyncSection.defaults => AppIcons.tune_outlined,
  SyncSection.snippets => AppIcons.code_outlined,
  SyncSection.forwards => AppIcons.swap_horiz,
  SyncSection.bookmarks => AppIcons.bookmark_border,
  SyncSection.knownHosts => AppIcons.verified_user_outlined,
  SyncSection.settings => AppIcons.settings_outlined,
  SyncSection.ai => AppIcons.auto_awesome_outlined,
  SyncSection.credentials => AppIcons.lock_outline,
  SyncSection.localTerminals => AppIcons.terminal,
  SyncSection.localBookmarks => AppIcons.bookmark_border,
  SyncSection.translation => AppIcons.translate,
};

String _time(BuildContext context, DateTime time) {
  final local = time.toLocal();
  return '${MaterialLocalizations.of(context).formatShortDate(local)} ${TimeOfDay.fromDateTime(local).format(context)}';
}

enum _More { edit, contents, passphrase, unsafe, rebuild, disconnect, purge }

/// The "Sync" settings section (docs/UI.md, docs/WEBDAV_SYNC.md).
class SyncSettings extends ConsumerStatefulWidget {
  const SyncSettings({super.key, this.mobile});

  /// Overrides mobile category defaults and availability for tests; defaults to [isMobilePlatform].
  final bool? mobile;

  @override
  ConsumerState<SyncSettings> createState() => _SyncSettingsState();
}

class _SyncSettingsState extends ConsumerState<SyncSettings> {
  final _form = GlobalKey<FormState>();
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _folder = TextEditingController(text: const WebDavConfig().folder);
  var _busy = false, _editing = false, _tested = false, _unsafe = false;
  String? _error;

  SyncController get _sync => ref.read(syncProvider.notifier);
  bool get _isMobile => widget.mobile ?? isMobilePlatform;
  Iterable<SyncCategory> get _availableCategories => _isMobile ? SyncCategory.mobileAvailable : SyncCategory.values;

  @override
  void dispose() {
    for (final c in [_url, _username, _password, _folder]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _tested = false;
    });
    try {
      await action();
    } on SyncError catch (e) {
      if (mounted) setState(() => _error = syncErrorText(AppLocalizations.of(context), e));
    } on Exception {
      if (mounted) setState(() => _error = AppLocalizations.of(context).errSave);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Retries [action] once the user trusts a certificate the system does not; false when they decline.
  Future<T?> _withCertificate<T>(Future<T> Function(String? pinned) action) async {
    String? pinned;
    while (true) {
      try {
        return await action(pinned);
      } on SyncError catch (e) {
        final fingerprint = e.certificate;
        if (e.failure != SyncFailure.certificate || fingerprint == null || fingerprint == pinned || !mounted) rethrow;
        if (!await _trustDialog(fingerprint)) return null;
        pinned = fingerprint;
      }
    }
  }

  Future<WebDavDraft> _draft() async {
    final draft = await _sync.connectionDraft(
      url: _url.text.trim(),
      username: _username.text.trim(),
      folder: _folder.text.trim(),
      password: _password.text,
    );
    return _unsafe ? _unsafeDraft(draft) : draft;
  }

  Future<void> _testConnection() => _run(() async {
    if (!(_form.currentState?.validate() ?? false)) return;
    final draft = await _draft();
    if (!mounted) return;
    final result = await _withCertificate(
      (pinned) => _withUnsafe((unsafe) {
        final candidate = _withPin(draft, pinned);
        return _sync.probe(unsafe ? _unsafeDraft(candidate) : candidate, checkWrites: !unsafe);
      }),
    );
    if (result != null && mounted) setState(() => _tested = true);
  });

  WebDavDraft _withPin(WebDavDraft draft, String? pinned) =>
      pinned == null ? draft : WebDavDraft(draft.config.copyWith(pinnedCertificate: () => pinned), draft.password);

  WebDavDraft _unsafeDraft(WebDavDraft draft) =>
      WebDavDraft(draft.config.copyWith(allowUnsafeWrites: true), draft.password);

  /// Offers the risk-flagged opt-in once when the server ignores conditional writes.
  Future<T> _withUnsafe<T>(Future<T> Function(bool unsafe) action) async {
    try {
      return await action(_unsafe);
    } on SyncError catch (e) {
      if (e.failure != SyncFailure.readOnly || !mounted) rethrow;
      if (!await _unsafeDialog()) rethrow;
      setState(() => _unsafe = true);
      return action(true);
    }
  }

  void _edit(WebDavConfig config) {
    _url.text = config.url;
    _username.text = config.username;
    _folder.text = config.folder;
    _password.clear();
    setState(() {
      _editing = true;
      _unsafe = config.allowUnsafeWrites;
      _error = null;
      _tested = false;
    });
  }

  void _finishEditing() {
    _password.clear();
    setState(() {
      _editing = false;
      _unsafe = false;
      _error = null;
      _tested = false;
    });
  }

  Future<void> _connect() => _run(() async {
    if (!(_form.currentState?.validate() ?? false)) return;
    final draft = await _draft();
    if (!mounted) return;
    final result = await _withCertificate((pinned) async {
      final candidate = _withPin(draft, pinned);
      if (_editing && await _sync.updateConnection(candidate)) return (draft: candidate, exists: true, updated: true);
      return (
        draft: candidate,
        exists: await _withUnsafe((unsafe) {
          final tested = unsafe ? _unsafeDraft(candidate) : candidate;
          return _sync.probe(tested, checkWrites: !unsafe);
        }),
        updated: false,
      );
    });
    if (result == null || !mounted) return;
    if (result.updated) {
      _finishEditing();
      return;
    }
    final exists = result.exists;
    final config = result.draft.config;
    final l = AppLocalizations.of(context);
    final initial = ref.read(syncProvider).connected
        ? {...config.categories, if (config.credentials) SyncCategory.credentials}
        : _isMobile
        ? SyncCategory.mobileDefaults
        : SyncCategory.defaults;
    final selected = await chooseSyncCategories(
      context,
      title: l.syncContents,
      action: l.syncContinue,
      initial: initial,
      available: _availableCategories,
      allowEmpty: exists,
    );
    if (selected == null || !mounted) return;
    final chosen = WebDavDraft(
      config.copyWith(
        categories: selected.difference({SyncCategory.credentials}),
        credentials: selected.contains(SyncCategory.credentials),
        allowUnsafeWrites: _unsafe,
      ),
      result.draft.password,
    );
    var conflicts = const <SyncConflict>[];
    final done = await _passphraseDialog(
      title: exists ? AppLocalizations.of(context).syncUnlockTitle : AppLocalizations.of(context).syncCreateTitle,
      repeat: !exists,
      submit: (passphrase) async {
        if (exists) {
          conflicts = await _sync.unlock(chosen, passphrase);
        } else {
          await _sync.create(chosen, passphrase);
        }
      },
    );
    if (done && conflicts.isNotEmpty && mounted) await _resolve(conflicts);
    if (done && mounted) {
      _password.clear();
      if (_editing) setState(() => _editing = false);
    }
  });

  Future<void> _syncNow() => _run(() async {
    var conflicts = await _withCertificate((pinned) async {
      if (pinned != null) await _sync.trustCertificate(pinned);
      return _sync.sync();
    });
    if (conflicts != null && conflicts.isNotEmpty) await _resolve(conflicts);
  });

  Future<void> _resolve(List<SyncConflict> conflicts) async {
    while (conflicts.isNotEmpty) {
      if (!mounted) return;
      final choices = await showAppDialog<Map<String, SyncSide>>(
        context: context,
        builder: (_) => SyncConflictDialog(conflicts, ref.read(syncLocalProvider)),
      );
      if (choices == null) return;
      conflicts = [
        for (final c in await _sync.sync(choices: choices))
          if (!choices.containsKey(c.key)) c,
      ];
    }
  }

  Future<void> _unlock() async {
    var conflicts = const <SyncConflict>[];
    final done = await _passphraseDialog(
      title: AppLocalizations.of(context).syncUnlockTitle,
      submit: (passphrase) async => conflicts = await _sync.unlockSaved(passphrase),
    );
    if (done && conflicts.isNotEmpty && mounted) await _resolve(conflicts);
  }

  Future<void> _more(_More action) async {
    final l = AppLocalizations.of(context);
    switch (action) {
      case _More.edit:
        _edit(ref.read(syncProvider).config);
      case _More.contents:
        await _choose(ref.read(syncProvider).config);
      case _More.passphrase:
        await _passphraseDialog(title: l.syncChangePassphrase, repeat: true, submit: _sync.changePassphrase);
      case _More.unsafe:
        final allowed = ref.read(syncProvider).config.allowUnsafeWrites;
        if (!allowed && !await _unsafeDialog()) return;
        await _run(() => _sync.setUnsafeWrites(!allowed));
      case _More.rebuild:
        final confirmed = await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            title: Text(l.syncRebuild),
            content: Text(l.syncRebuildConfirm),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l.cancel)),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(l.syncRebuild),
              ),
            ],
          ),
        );
        if (confirmed == true && mounted) {
          await _passphraseDialog(title: l.syncCreateTitle, repeat: true, submit: _sync.rebuild);
        }
      case _More.disconnect:
        await _run(_sync.disconnect);
      case _More.purge:
        final purge = await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            title: Text(l.syncCredentialsRemove),
            content: Text(l.syncPurgeWarning),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.syncCredentialsRemove)),
            ],
          ),
        );
        if (purge == true && mounted) await _run(() => _sync.setCredentials(false, purge: true));
    }
  }

  Future<void> _choose(WebDavConfig config) async {
    final l = AppLocalizations.of(context);
    final selected = await chooseSyncCategories(
      context,
      title: l.syncContents,
      action: l.save,
      initial: {...config.categories, if (config.credentials) SyncCategory.credentials},
      available: _availableCategories,
      allowEmpty: true,
    );
    if (selected == null || !mounted) return;
    await _run(
      () => _sync.setCategories(
        selected.difference({SyncCategory.credentials}),
        credentials: selected.contains(SyncCategory.credentials),
      ),
    );
  }

  Future<bool> _unsafeDialog() async {
    final l = AppLocalizations.of(context);
    return await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            icon: Icon(AppIcons.gpp_maybe_outlined),
            title: Text(l.syncUnsafeTitle),
            content: Text(l.syncUnsafePrompt),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l.cancel)),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(l.syncUnsafeEnable),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<bool> _trustDialog(String fingerprint) async {
    final l = AppLocalizations.of(context);
    final grouped = [
      for (var i = 0; i < fingerprint.length; i += 2) fingerprint.substring(i, (i + 2).clamp(0, fingerprint.length)),
    ].join(':').toUpperCase();
    return await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            width: 480,
            icon: Icon(AppIcons.gpp_maybe_outlined),
            title: Text(l.syncErrCertificate),
            content: SelectableText('SHA-256\n$grouped', style: const TextStyle(fontFamily: 'monospace')),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l.cancel)),
              FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(l.syncTrustCertificate)),
            ],
          ),
        ) ??
        false;
  }

  Future<bool> _passphraseDialog({
    required String title,
    bool repeat = false,
    required Future<void> Function(String passphrase) submit,
  }) async =>
      await showAppDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => BackupPassphraseDialog(title: title, repeat: repeat, submit: submit),
      ) ??
      false;

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(syncProvider);
    return status.connected && !_editing ? _connected(context, status) : _connectForm(context);
  }

  Widget _connectForm(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    const gap = SizedBox(height: Space.lg);
    return Form(
      key: _form,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_editing) ...[
            Text(
              l.syncSetupHint,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            gap,
          ],
          PrivacyTextFormField(
            controller: _url,
            onlyWhenSensitive: true,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(labelText: l.syncServer, hintText: 'https://dav.example.com/dav/'),
            validator: (value) => switch (checkWebDavUrl(value!)) {
              WebDavUrlProblem.invalid => l.syncUrlInvalid,
              WebDavUrlProblem.insecure => l.syncUrlInsecure,
              null => null,
            },
          ),
          gap,
          TextFormField(
            controller: _username,
            autocorrect: false,
            decoration: InputDecoration(labelText: l.username),
          ),
          gap,
          TextFormField(
            controller: _password,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: l.password, helperText: _editing ? l.syncPasswordKeep : null),
          ),
          gap,
          TextFormField(
            controller: _folder,
            autocorrect: false,
            decoration: InputDecoration(labelText: l.syncFolder),
            validator: (value) => folderSegments(value!) == null ? l.syncFolderInvalid : null,
            onFieldSubmitted: (_) => _connect(),
          ),
          if (_error != null) ...[
            const SizedBox(height: Space.sm),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
          ] else if (_unsafe) ...[
            const SizedBox(height: Space.sm),
            Text(l.syncUnsafeWarn),
          ] else if (_tested) ...[
            const SizedBox(height: Space.sm),
            Text(l.syncTestOk),
          ],
          gap,
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Space.sm,
            runSpacing: Space.sm,
            children: [
              if (_editing) TextButton(onPressed: _busy ? null : _finishEditing, child: Text(l.cancel)),
              OutlinedButton(onPressed: _busy ? null : _testConnection, child: Text(l.syncTest)),
              FilledButton(onPressed: _busy ? null : _connect, child: Text(_editing ? l.save : l.syncConnectSave)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _connected(BuildContext context, SyncStatus status) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final error = status.error?.failure;
    final locked = const {
      SyncFailure.passphrase,
      SyncFailure.wrongPassphrase,
      SyncFailure.vaultChanged,
    }.contains(error);
    final working = _busy || status.running;
    final String line;
    var failed = false;
    if (status.running) {
      line = l.syncRunning;
    } else if (_error != null || error != null) {
      failed = true;
      line = error == SyncFailure.conflicts
          ? l.syncConflictsPending(status.conflicts.length)
          : _error ?? syncFailureText(l, error!);
    } else if (status.lastSync != null) {
      line = l.syncLast(_time(context, status.lastSync!), status.revision ?? 0);
    } else {
      line = l.syncNever;
    }
    final statusText = Text(line, style: failed ? TextStyle(color: theme.colorScheme.error) : null);
    final primaryButton = locked
        ? FilledButton(onPressed: working ? null : _unlock, child: Text(l.syncUnlock))
        : FilledButton(
            onPressed: working
                ? null
                : error == SyncFailure.conflicts && status.conflicts.isNotEmpty
                ? () => _run(() => _resolve(status.conflicts))
                : _syncNow,
            child: Text(l.syncNow),
          );
    final historyButton = OutlinedButton(
      onPressed: working || locked
          ? null
          : () => showAppDialog<void>(context: context, builder: (_) => _HistoryDialog(mobile: _isMobile)),
      child: Text(l.syncHistory),
    );
    final menuButton = AppMenuButton<_More>(
      enabled: !working,
      items: () => [
        AppMenuItem(value: _More.edit, label: l.edit, enabled: !status.running),
        AppMenuItem(value: _More.contents, label: l.syncContents, enabled: !status.running),
        AppMenuItem(value: _More.passphrase, label: l.syncChangePassphrase, enabled: !locked),
        if (!locked)
          AppMenuItem(
            value: _More.unsafe,
            label: status.config.allowUnsafeWrites ? l.syncUnsafeDisable : l.syncUnsafeEnable,
            destructive: !status.config.allowUnsafeWrites,
          ),
        AppMenuItem(value: _More.rebuild, label: l.syncRebuild, destructive: true),
        if (!locked) AppMenuItem(value: _More.purge, label: l.syncCredentialsRemove, destructive: true),
        AppMenuItem(value: _More.disconnect, label: l.syncDisconnect),
      ],
      onSelected: (action) => unawaited(_more(action)),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth < 460
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    statusText,
                    const SizedBox(height: Space.md),
                    Wrap(
                      spacing: Space.sm,
                      runSpacing: Space.sm,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [primaryButton, historyButton, menuButton],
                    ),
                  ],
                )
              : Row(
                  children: [
                    Expanded(child: statusText),
                    const SizedBox(width: Space.sm),
                    primaryButton,
                    const SizedBox(width: Space.sm),
                    historyButton,
                    menuButton,
                  ],
                ),
        ),
        if (status.config.allowUnsafeWrites) ...[
          const SizedBox(height: Space.xs),
          Text(l.syncUnsafeWarn, style: theme.textTheme.bodySmall),
        ],
        const SizedBox(height: Space.lg),
        AppToggleRow(
          title: l.syncAuto,
          value: status.config.autoSync,
          onChanged: working ? null : (value) => _run(() => _sync.setAutoSync(value)),
        ),
        if (status.retained) Text(l.syncProtectedOwners),
      ],
    );
  }
}

/// Asks for the sync passphrase and runs [submit] with it, staying open on failure.
class BackupPassphraseDialog extends StatefulWidget {
  const BackupPassphraseDialog({super.key, required this.title, required this.repeat, required this.submit});

  final String title;
  final bool repeat;
  final Future<void> Function(String passphrase) submit;

  @override
  State<BackupPassphraseDialog> createState() => _PassphraseDialogState();
}

class _PassphraseDialogState extends State<BackupPassphraseDialog> {
  final _form = GlobalKey<FormState>();
  final _first = TextEditingController(), _second = TextEditingController();
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || !(_form.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.submit(_first.text);
      if (mounted) Navigator.of(context).pop(true);
    } on SyncError catch (e) {
      if (mounted) setState(() => _error = syncErrorText(AppLocalizations.of(context), e));
    } on Exception {
      if (mounted) setState(() => _error = AppLocalizations.of(context).errSave);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AppDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _first,
                autofocus: true,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                enabled: !_busy,
                decoration: InputDecoration(labelText: l.syncPassphrase),
                validator: (v) => widget.repeat && v!.length < minPassphraseLength ? l.syncPassphraseShort : null,
                onFieldSubmitted: (_) => widget.repeat ? null : _submit(),
              ),
              if (widget.repeat) ...[
                const SizedBox(height: Space.lg),
                TextFormField(
                  controller: _second,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  enabled: !_busy,
                  decoration: InputDecoration(labelText: l.syncPassphraseRepeat),
                  validator: (v) => v != _first.text ? l.syncPassphraseMismatch : null,
                  onFieldSubmitted: (_) => _submit(),
                ),
              ],
              if (_busy) ...[const SizedBox(height: Space.lg), const LinearProgressIndicator()],
              if (_error != null) ...[
                const SizedBox(height: Space.sm),
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(false), child: Text(l.cancel)),
        FilledButton(onPressed: _busy ? null : _submit, child: Text(l.syncContinue)),
      ],
    );
  }
}

class SyncConflictDialog extends StatefulWidget {
  const SyncConflictDialog(this.conflicts, this.local, {super.key, this.backup = false});

  final bool backup;

  final List<SyncConflict> conflicts;
  final SyncLocal local;

  @override
  State<SyncConflictDialog> createState() => _ConflictDialogState();
}

class _ConflictDialogState extends State<SyncConflictDialog> {
  late final _choices = {for (final c in widget.conflicts) c.key: SyncSide.local};

  void _all(SyncSide side) => setState(() {
    for (final c in widget.conflicts) {
      if (widget.backup && c.section == SyncSection.credentials && side == SyncSide.remote) continue;
      _choices[c.key] = side;
    }
  });

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AppDialog(
      width: 560,
      title: Text(l.syncConflictsTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Space.xs,
            runSpacing: Space.xs,
            children: [
              TextButton(onPressed: () => _all(SyncSide.local), child: Text(l.syncAllLocal)),
              TextButton(
                onPressed: () => _all(SyncSide.remote),
                child: Text(widget.backup ? l.backupAll : l.syncAllRemote),
              ),
            ],
          ),
          Flexible(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final narrow = constraints.maxWidth < 380;
                return ListView(
                  shrinkWrap: true,
                  children: [
                    for (final c in widget.conflicts)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: Space.xs),
                        child: () {
                          final icon = Tooltip(
                            message: syncSectionName(l, c.section),
                            child: Icon(_sectionIcon(c.section), size: 18, color: theme.colorScheme.onSurfaceVariant),
                          );
                          final label = Text(
                            c.id == singleItem
                                ? syncSectionName(l, c.section)
                                : widget.local.label(c.section, c.id, c.hasLocal ? c.local : c.remote),
                            overflow: TextOverflow.ellipsis,
                          );
                          final picker = AppSegmented<SyncSide>(
                            segments: {
                              SyncSide.local: c.hasLocal ? l.syncLocal : '${l.syncLocal} · ${l.syncDeleted}',
                              SyncSide.remote: widget.backup
                                  ? l.backupCopy
                                  : c.hasRemote
                                  ? l.syncRemote
                                  : '${l.syncRemote} · ${l.syncDeleted}',
                            },
                            selected: _choices[c.key]!,
                            onChanged: (side) => setState(() => _choices[c.key] = side),
                          );
                          if (narrow) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    icon,
                                    const SizedBox(width: Space.sm),
                                    Expanded(child: label),
                                  ],
                                ),
                                const SizedBox(height: Space.xs),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: FittedBox(fit: BoxFit.scaleDown, child: picker),
                                ),
                              ],
                            );
                          }
                          return Row(
                            children: [
                              icon,
                              const SizedBox(width: Space.sm),
                              Expanded(child: label),
                              const SizedBox(width: Space.sm),
                              picker,
                            ],
                          );
                        }(),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.of(context).pop(Map.of(_choices)), child: Text(l.syncContinue)),
      ],
    );
  }
}

class _HistoryDialog extends ConsumerStatefulWidget {
  const _HistoryDialog({this.mobile = false});

  final bool mobile;

  @override
  ConsumerState<_HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends ConsumerState<_HistoryDialog> {
  List<VaultVersion>? _versions;
  VaultVersion? _selected;
  VaultSummary? _summary;
  String? _passphrase, _error;
  var _busy = true;

  SyncController get _sync => ref.read(syncProvider.notifier);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _guard(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on SyncError catch (e) {
      if (mounted) setState(() => _error = syncErrorText(AppLocalizations.of(context), e));
    } on Exception {
      if (mounted) setState(() => _error = AppLocalizations.of(context).errSave);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() => _guard(() async {
    final versions = await _sync.versions();
    if (mounted) setState(() => _versions = versions);
  });

  Future<void> _select(VaultVersion version) async {
    setState(() {
      _selected = version;
      _summary = null;
      _passphrase = null;
    });
    await _guard(() async {
      try {
        final summary = await _sync.inspect(version);
        if (mounted && _selected == version) setState(() => _summary = summary);
      } on SyncError catch (e) {
        if (e.failure != SyncFailure.passphrase || !mounted) rethrow;
        // An older version may be under a passphrase that has changed since.
        final l = AppLocalizations.of(context);
        await showAppDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => BackupPassphraseDialog(
            title: l.syncOldPassphrase,
            repeat: false,
            submit: (passphrase) async {
              final summary = await _sync.inspect(version, passphrase: passphrase);
              if (mounted && _selected == version) {
                setState(() {
                  _summary = summary;
                  _passphrase = passphrase;
                });
              }
            },
          ),
        );
      }
    });
  }

  Future<void> _restore() async {
    final version = _selected;
    if (version == null) return;
    final summary = _summary;
    if (summary == null) return;
    final allowed = widget.mobile ? SyncCategory.mobileAvailable : SyncCategory.values;
    final counts = {
      for (final c in allowed)
        if (c.sections.any(summary.counts.containsKey))
          c: c.sections.fold<int>(0, (n, s) => n + (summary.counts[s] ?? 0)),
    };
    final l = AppLocalizations.of(context);
    final selected = await chooseSyncCategories(
      context,
      title: l.syncRestore,
      action: l.syncRestore,
      initial: counts.keys.toSet().difference({
        SyncCategory.credentials,
        SyncCategory.knownHosts,
        if (widget.mobile) SyncCategory.settings,
      }),
      available: counts.keys,
      counts: counts,
      note: l.syncRestorePublish,
    );
    if (selected == null || !mounted) return;
    await _guard(() async {
      await _sync.restore(version, passphrase: _passphrase, categories: selected);
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final summary = _summary;
    return AppDialog(
      width: 520,
      title: Text(l.syncHistory),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final v in _versions ?? const <VaultVersion>[])
                  ListRowSurface.tile(
                    ListTile(
                      dense: true,
                      selected: v == _selected,
                      title: Text(
                        '#${v.revision}${v.current ? ' · ${l.syncCurrent}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Text(_time(context, v.time)),
                      onTap: _busy ? null : () => _select(v),
                    ),
                  ),
              ],
            ),
          ),
          if (summary != null) ...[
            const Divider(),
            Text('${summary.device} · ${_time(context, summary.savedAt)}', style: theme.textTheme.titleSmall),
            const SizedBox(height: Space.xs),
            Wrap(
              spacing: Space.md,
              runSpacing: Space.xs,
              children: [
                for (final MapEntry(:key, :value) in summary.counts.entries)
                  if (value > 0 && key != SyncSection.defaults && key != SyncSection.ai)
                    Text('${syncSectionName(l, key)} $value', style: theme.textTheme.bodySmall),
              ],
            ),
          ],
          if (_busy) ...[const SizedBox(height: Space.sm), const LinearProgressIndicator()],
          if (_error != null) ...[
            const SizedBox(height: Space.sm),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(l.close)),
        FilledButton(onPressed: _busy || summary == null ? null : _restore, child: Text(l.syncRestore)),
      ],
    );
  }
}
