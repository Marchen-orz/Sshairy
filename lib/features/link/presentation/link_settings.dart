import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/badges.dart';
import '../../../design/controls.dart';
import '../../../design/dialog.dart';
import '../../../design/form_field.dart';
import '../../../design/menu.dart';
import '../../../design/privacy.dart';
import '../../../design/select.dart';
import '../../../design/text_prompt.dart';
import '../../../design/theme.dart';
import '../../../foundation/privacy.dart';
import '../../../foundation/result.dart';
import '../../../l10n/app_localizations.dart';
import '../../settings/api.dart';
import '../adapters/qr_adapter.dart';
import '../application/link_service.dart';
import '../domain/protocol.dart';
import 'link_pairing.dart';

/// Optional item catalog supplied by app composition for the explicit desktop credential push dialog.
typedef LinkCredentialCatalog = ({
  List<({String id, String label})> hosts,
  List<({String id, String label})> keys,
  String? aiProfileLabel,
});

final linkCredentialCatalogProvider = Provider<LinkCredentialCatalog Function()>(
  (_) =>
      () => (hosts: const [], keys: const [], aiProfileLabel: null),
);

/// Desktop sidebar flyout for Sshairy Link (docs/MOBILE.md §4-5).
class LinkSettings extends ConsumerStatefulWidget {
  const LinkSettings({super.key});

  @override
  ConsumerState<LinkSettings> createState() => _LinkSettingsState();
}

class _LinkSettingsState extends ConsumerState<LinkSettings> {
  final _portController = TextEditingController();
  final _nameController = TextEditingController();
  final _portFocus = FocusNode();
  final _nameFocus = FocusNode();
  Timer? _portTimer;
  Timer? _nameTimer;
  Timer? _noticeTimer;
  late String _syncedPort;
  late String _syncedName;
  String? _notice;
  bool _noticeError = false;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _syncedPort = '${settings.get(SettingKeys.linkPort)}';
    _syncedName = settings.get(SettingKeys.linkDeviceName) ?? '';
    _portController.text = _syncedPort;
    _nameController.text = _syncedName;
    _portFocus.addListener(_onPortFocusChange);
    _nameFocus.addListener(_onNameFocusChange);
  }

  @override
  void dispose() {
    _portTimer?.cancel();
    _nameTimer?.cancel();
    _noticeTimer?.cancel();
    _portFocus
      ..removeListener(_onPortFocusChange)
      ..dispose();
    _nameFocus
      ..removeListener(_onNameFocusChange)
      ..dispose();
    _portController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  void _syncExternal(Settings settings) {
    final port = '${settings.get(SettingKeys.linkPort)}';
    final name = settings.get(SettingKeys.linkDeviceName) ?? '';
    if (port != _syncedPort) {
      if (!_portFocus.hasFocus || _portController.text.trim() == _syncedPort) {
        _portController.text = port;
      }
      _syncedPort = port;
    }
    if (name != _syncedName) {
      if (!_nameFocus.hasFocus || _nameController.text.trim() == _syncedName) {
        _nameController.text = name;
      }
      _syncedName = name;
    }
  }

  int? get _parsedPort {
    final parsed = int.tryParse(_portController.text.trim());
    return parsed != null && SettingKeys.linkPort.accepts(parsed) ? parsed : null;
  }

  String get _trimmedName => _nameController.text.trim();

  bool get _nameValid => SettingKeys.linkDeviceName.accepts(_trimmedName.isEmpty ? null : _trimmedName);

  void _showNotice(String text, {bool error = false}) {
    if (!mounted) return;
    _noticeTimer?.cancel();
    setState(() {
      _notice = text;
      _noticeError = error;
    });
    _noticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _notice == text) {
        setState(() {
          _notice = null;
          _noticeError = false;
        });
      }
    });
  }

  Map<String, Object?> _pendingTextUpdates() {
    final settings = ref.read(settingsProvider);
    final updates = <String, Object?>{};
    final port = _parsedPort;
    if (port != null && port != settings.get(SettingKeys.linkPort)) {
      updates[SettingKeys.linkPort.key] = port;
    }
    final name = _trimmedName;
    if (_nameValid && name != (settings.get(SettingKeys.linkDeviceName) ?? '')) {
      updates[SettingKeys.linkDeviceName.key] = name.isEmpty ? null : name;
    }
    return updates;
  }

  Future<void> _applyPatch(Map<String, Object?> updates) async {
    if (updates.isEmpty) return;
    final notifier = ref.read(settingsProvider.notifier);
    try {
      final result = await notifier.patch(updates);
      if (!mounted) return;
      if (result is Ok<void>) {
        if (updates.containsKey(SettingKeys.linkPort.key)) {
          _syncedPort = '${updates[SettingKeys.linkPort.key]}';
        }
        if (updates.containsKey(SettingKeys.linkDeviceName.key)) {
          _syncedName = (updates[SettingKeys.linkDeviceName.key] as String?) ?? '';
        }
      } else {
        _showNotice(AppLocalizations.of(context).errSave, error: true);
      }
    } on Object {
      if (mounted) _showNotice(AppLocalizations.of(context).errSave, error: true);
    }
  }

  Future<void> _saveBool(SettingDef<bool> setting, bool value) {
    _portTimer?.cancel();
    _nameTimer?.cancel();
    final updates = _pendingTextUpdates()..[setting.key] = value;
    return _applyPatch(updates);
  }

  void _schedulePortSave() {
    _portTimer?.cancel();
    final parsed = _parsedPort;
    if (parsed == null || parsed == ref.read(settingsProvider).get(SettingKeys.linkPort)) return;
    _portTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) unawaited(_commitPort());
    });
  }

  void _scheduleNameSave() {
    _nameTimer?.cancel();
    final name = _trimmedName;
    if (!_nameValid || name == (ref.read(settingsProvider).get(SettingKeys.linkDeviceName) ?? '')) return;
    _nameTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) unawaited(_commitName());
    });
  }

  Future<void> _commitPort() {
    _portTimer?.cancel();
    final parsed = _parsedPort;
    if (parsed == null || parsed == ref.read(settingsProvider).get(SettingKeys.linkPort)) return Future.value();
    return _applyPatch({SettingKeys.linkPort.key: parsed});
  }

  Future<void> _commitName() {
    _nameTimer?.cancel();
    final name = _trimmedName;
    if (!_nameValid || name == (ref.read(settingsProvider).get(SettingKeys.linkDeviceName) ?? '')) {
      return Future.value();
    }
    return _applyPatch({SettingKeys.linkDeviceName.key: name.isEmpty ? null : name});
  }

  void _onPortFocusChange() {
    if (_portFocus.hasFocus || !mounted) return;
    _portTimer?.cancel();
    final parsed = _parsedPort;
    if (parsed == null) {
      final saved = '${ref.read(settingsProvider).get(SettingKeys.linkPort)}';
      setState(() {
        _syncedPort = saved;
        _portController.text = saved;
      });
      return;
    }
    if (parsed != ref.read(settingsProvider).get(SettingKeys.linkPort)) {
      unawaited(_commitPort());
    }
  }

  void _onNameFocusChange() {
    if (_nameFocus.hasFocus || !mounted) return;
    _nameTimer?.cancel();
    if (!_nameValid) {
      final saved = ref.read(settingsProvider).get(SettingKeys.linkDeviceName) ?? '';
      setState(() {
        _syncedName = saved;
        _nameController.text = saved;
      });
      return;
    }
    final name = _trimmedName;
    if (_nameController.text != name) _nameController.text = name;
    if (name != (ref.read(settingsProvider).get(SettingKeys.linkDeviceName) ?? '')) {
      unawaited(_commitName());
    }
  }

  Future<void> _flushPending() {
    _portTimer?.cancel();
    _nameTimer?.cancel();
    return _applyPatch(_pendingTextUpdates());
  }

  Future<void> _close() async {
    await _flushPending();
    if (mounted) await Navigator.maybePop(context);
  }

  void _offerUpdate(LinkPeer peer) {
    if (!ref.read(linkHostControllerProvider).requestUpdate(peer.deviceId)) {
      _showNotice(AppLocalizations.of(context).linkUpdateOfferFailed);
    }
  }

  Future<void> _pushCredentials(LinkPeer peer) async {
    final catalog = ref.read(linkCredentialCatalogProvider)();
    final selectedHosts = <String>{};
    final selectedKeys = <String>{};
    var includeAiKey = false;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) {
        final l = AppLocalizations.of(context);
        return StatefulBuilder(
          builder: (context, setModal) => AppDialog(
            title: Text(l.linkPushCredentialsTitle(peer.label)),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (catalog.aiProfileLabel != null) ...[
                    Text('AI', style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(height: Space.xs),
                    AppToggleRow(
                      title: catalog.aiProfileLabel!,
                      checkbox: true,
                      value: includeAiKey,
                      onChanged: (v) => setModal(() => includeAiKey = v),
                    ),
                    const SizedBox(height: Space.sm),
                  ],
                  if (catalog.hosts.isNotEmpty) ...[
                    Text(l.hosts, style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(height: Space.xs),
                    for (final h in catalog.hosts)
                      AppToggleRow(
                        title: h.label,
                        checkbox: true,
                        value: selectedHosts.contains(h.id),
                        onChanged: (v) => setModal(() => v ? selectedHosts.add(h.id) : selectedHosts.remove(h.id)),
                      ),
                  ],
                  if (catalog.keys.isNotEmpty) ...[
                    const SizedBox(height: Space.sm),
                    Text(l.keys, style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(height: Space.xs),
                    for (final k in catalog.keys)
                      AppToggleRow(
                        title: k.label,
                        checkbox: true,
                        value: selectedKeys.contains(k.id),
                        onChanged: (v) => setModal(() => v ? selectedKeys.add(k.id) : selectedKeys.remove(k.id)),
                      ),
                  ],
                  if (catalog.hosts.isEmpty && catalog.keys.isEmpty && catalog.aiProfileLabel == null)
                    Text(l.linkPushCredentialsEmpty, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
              FilledButton(
                onPressed: selectedHosts.isEmpty && selectedKeys.isEmpty && !includeAiKey
                    ? null
                    : () => Navigator.pop(context, true),
                child: Text(l.linkPushCredentials),
              ),
            ],
          ),
        );
      },
    );
    if (confirmed != true || !mounted) return;
    final sent = await ref
        .read(linkHostControllerProvider)
        .pushOptInCredentials(peer.deviceId, hostIds: selectedHosts, keyIds: selectedKeys, includeAiKey: includeAiKey);
    if (!mounted) return;
    final l = AppLocalizations.of(context);
    _showNotice(sent ? l.linkPushCredentialsSent(peer.label) : l.linkPushCredentialsEmpty);
  }

  Future<void> _renamePeer(LinkHostController host, LinkPeer peer) async {
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) =>
          TextPromptDialog(title: AppLocalizations.of(context).rename, initial: peer.label, hint: peer.name),
    );
    if (name != null) await host.renamePeer(peer.deviceId, name);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = BrandPalette.of(context);
    final settings = ref.watch(settingsProvider);
    _syncExternal(settings);
    final host = ref.watch(linkHostControllerProvider);
    final enabled = settings.get(SettingKeys.linkEnabled);
    final discovery = settings.get(SettingKeys.linkDiscovery);
    final savedName = settings.get(SettingKeys.linkDeviceName) ?? '';
    final portError = _parsedPort == null ? '1024–65535' : null;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);

    void copy(String text) {
      unawaited(Clipboard.setData(ClipboardData(text: text)));
      _showNotice(l.linkCopied);
    }

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) unawaited(_flushPending());
      },
      child: ListenableBuilder(
        listenable: host,
        builder: (context, _) {
          final pairing = host.activePairing;
          final state = host.failed
              ? scheme.error
              : host.running
              ? palette.success
              : null;
          final heroFill = enabled ? toneFill(context, scheme.primary, scheme.surface) : scheme.surface;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: Text(l.linkTitle, style: theme.textTheme.titleMedium)),
                  IconButton(tooltip: l.close, onPressed: () => unawaited(_close()), icon: Icon(AppIcons.close)),
                ],
              ),
              const SizedBox(height: Space.sm),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _Card(
                        color: heroFill,
                        border: enabled ? scheme.primary.withValues(alpha: .28) : null,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            MergeSemantics(
                              child: InkWell(
                                borderRadius: BorderRadius.circular(Radii.control),
                                onTap: () => unawaited(_saveBool(SettingKeys.linkEnabled, !enabled)),
                                child: Row(
                                  children: [
                                    AppIconBadge(
                                      icon: AppIcons.phonelink_rounded,
                                      size: 44,
                                      tone: enabled ? scheme.primary : null,
                                    ),
                                    const SizedBox(width: Space.md),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(l.linkEnabled, style: theme.textTheme.titleSmall),
                                          const SizedBox(height: 3),
                                          AppStatusLabel(
                                            label: host.failed
                                                ? l.linkStartFailed
                                                : host.running
                                                ? l.linkRunning(host.port)
                                                : l.linkStopped,
                                            color: state,
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: Space.md),
                                    AppSwitch(
                                      key: const ValueKey('link-enabled-switch'),
                                      value: enabled,
                                      onChanged: (v) => unawaited(_saveBool(SettingKeys.linkEnabled, v)),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (host.running && host.addresses.isNotEmpty) ...[
                              const SizedBox(height: Space.md),
                              Padding(
                                padding: const EdgeInsets.only(left: 44 + Space.md),
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final addr in host.addresses)
                                      _AddressChip(
                                        address: '$addr:${host.port}',
                                        onCopy: () => copy('$addr:${host.port}'),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: Space.md),
                      _Card(
                        padding: const EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.lg, Space.sm),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: AppFormField(
                                    label: l.linkDeviceName,
                                    child: TextField(
                                      key: const ValueKey('link-name-field'),
                                      controller: _nameController,
                                      focusNode: _nameFocus,
                                      inputFormatters: [LengthLimitingTextInputFormatter(64)],
                                      decoration: AppFormField.decoration(context)
                                          .copyWith(hintText: savedName.isEmpty ? host.deviceName : null),
                                      onChanged: (_) => _scheduleNameSave(),
                                      onSubmitted: (_) => unawaited(_commitName()),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: Space.md),
                                SizedBox(
                                  width: 112,
                                  child: AppFormField(
                                    label: l.linkPort,
                                    child: TextField(
                                      key: const ValueKey('link-port-field'),
                                      controller: _portController,
                                      focusNode: _portFocus,
                                      keyboardType: TextInputType.number,
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                        LengthLimitingTextInputFormatter(5),
                                      ],
                                      decoration: AppFormField.decoration(context).copyWith(errorText: portError),
                                      onChanged: (_) {
                                        setState(() {});
                                        _schedulePortSave();
                                      },
                                      onSubmitted: (_) => unawaited(_commitPort()),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: Space.md),
                            Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: .6)),
                            _SwitchRow(
                              switchKey: const ValueKey('link-discovery-switch'),
                              icon: AppIcons.wifi_tethering_rounded,
                              title: l.linkDiscovery,
                              value: discovery,
                              onChanged: (v) => unawaited(_saveBool(SettingKeys.linkDiscovery, v)),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(Space.xs, Space.xl, 0, Space.sm),
                        child: Row(
                          children: [
                            Expanded(
                              child: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      l.linkPairedDevices,
                                      style: theme.textTheme.titleSmall,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (host.peers.isNotEmpty) ...[
                                    const SizedBox(width: Space.sm),
                                    AppTag(label: '${host.peers.length}'),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            if (pairing != null)
                              TextButton.icon(
                                key: const ValueKey('link-pair-button'),
                                onPressed: host.cancelPairing,
                                icon: Icon(AppIcons.close, size: 16),
                                label: Text(l.linkCancelPairing),
                              )
                            else
                              FilledButton.icon(
                                key: const ValueKey('link-pair-button'),
                                onPressed: host.running ? () => unawaited(host.startPairing()) : null,
                                icon: Icon(AppIcons.qr_code_2_rounded, size: 16),
                                label: Text(l.linkPairDevice),
                              ),
                          ],
                        ),
                      ),
                      AnimatedSize(
                        duration: Motion.of(context, Motion.panel),
                        curve: Motion.move,
                        alignment: Alignment.topCenter,
                        child: pairing == null
                            ? const SizedBox(width: double.infinity)
                            : Padding(
                                padding: const EdgeInsets.only(bottom: Space.md),
                                child: _PairingCard(
                                  key: const ValueKey('link-pairing-card'),
                                  pairing: pairing,
                                  addresses: host.addresses,
                                  onSelectHost: host.selectPairingHost,
                                  onCopy: () => copy(pairing.toUri()),
                                ),
                              ),
                      ),
                      if (host.peers.isEmpty && pairing == null)
                        _Card(
                          padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.xl),
                          child: Column(
                            children: [
                              AppIconBadge(icon: AppIcons.devices_other_rounded, size: 44),
                              const SizedBox(height: Space.md),
                              Text(l.linkNoPeers, textAlign: TextAlign.center),
                              const SizedBox(height: Space.sm),
                              Text(l.linkFirstPairHint, style: muted, textAlign: TextAlign.center),
                            ],
                          ),
                        )
                      else
                        for (final (i, peer) in host.peers.indexed) ...[
                          if (i > 0) const SizedBox(height: Space.sm),
                          _PeerCard(
                            peer: peer,
                            online: host.connectedDeviceIds.contains(peer.deviceId),
                            onUpdatePermissions: (perms) => unawaited(host.updatePermissions(peer.deviceId, perms)),
                            onPushCredentials: () => unawaited(_pushCredentials(peer)),
                            onRename: () => unawaited(_renamePeer(host, peer)),
                            onOfferUpdate: host.canOfferUpdate(peer.deviceId) ? () => _offerUpdate(peer) : null,
                            onDisconnect: () => host.disconnectPeer(peer.deviceId),
                            onRevoke: () => unawaited(host.revokePeer(peer.deviceId)),
                          ),
                        ],
                      _ComputersSection(onNotice: _showNotice),
                    ],
                  ),
                ),
              ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: Space.md),
                  child: Row(
                    children: [
                      Icon(
                        _noticeError ? AppIcons.error_outline_rounded : AppIcons.check_circle_outline_rounded,
                        size: 14,
                        color: _noticeError ? scheme.error : scheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _notice!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: _noticeError ? scheme.error : scheme.primary,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// A block on the flyout; [color] and [border] tint it for a live or highlighted state.
class _Card extends StatelessWidget {
  const _Card({required this.child, this.color, this.border, this.padding = const EdgeInsets.all(Space.lg)});

  final Widget child;
  final Color? color, border;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: Motion.of(context, Motion.normal),
      curve: Motion.move,
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? scheme.surface,
        borderRadius: BorderRadius.circular(Radii.card),
        border: Border.all(color: border ?? scheme.outlineVariant.withValues(alpha: .6)),
      ),
      child: child,
    );
  }
}

/// An icon, a title and a switch; the whole row toggles.
class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.switchKey,
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
  });

  final Key switchKey;
  final IconData icon;
  final String title;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: InkWell(
      borderRadius: BorderRadius.circular(Radii.control),
      onTap: () => onChanged(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Space.sm + 2),
        child: Row(
          children: [
            Icon(icon, size: 18, color: Theme.of(context).colorScheme.onSurfaceVariant),
            const SizedBox(width: Space.md),
            Expanded(child: Text(title)),
            const SizedBox(width: Space.md),
            AppSwitch(key: switchKey, value: value, onChanged: onChanged),
          ],
        ),
      ),
    ),
  );
}

/// One local address in a pill; tapping copies it.
class _AddressChip extends StatefulWidget {
  const _AddressChip({required this.address, required this.onCopy});

  final String address;
  final VoidCallback onCopy;

  @override
  State<_AddressChip> createState() => _AddressChipState();
}

class _AddressChipState extends State<_AddressChip> {
  var _revealed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!PrivacyScope.of(context) && _revealed) _revealed = false;
  }

  @override
  void didUpdateWidget(_AddressChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.address != widget.address && _revealed) _revealed = false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final privacy = PrivacyScope.of(context);
    final canReveal = privacy && containsSensitive(widget.address);
    return Material(
      type: MaterialType.transparency,
      child: Ink(
        decoration: BoxDecoration(
          color: scheme.surface.withValues(alpha: .75),
          borderRadius: BorderRadius.circular(Radii.pill),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Tooltip(
              message: AppLocalizations.of(context).copy,
              child: InkWell(
                borderRadius: BorderRadius.circular(Radii.pill),
                onTap: widget.onCopy,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Space.xs),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PrivacyText(
                        widget.address,
                        masked: canReveal && !_revealed,
                        style: mono(context, theme.textTheme.bodySmall),
                      ),
                      const SizedBox(width: 6),
                      Icon(AppIcons.copy_rounded, size: 12, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
            if (canReveal) ...[
              PrivacyEyeButton(
                revealed: _revealed,
                iconSize: 13,
                buttonSize: 22,
                onPressed: () => setState(() => _revealed = !_revealed),
              ),
              const SizedBox(width: 2),
            ],
          ],
        ),
      ),
    );
  }
}

/// The live pairing offer: QR, the spaced code, the time it has left and the address it advertises.
class _PairingCard extends StatelessWidget {
  const _PairingCard({
    super.key,
    required this.pairing,
    required this.addresses,
    required this.onSelectHost,
    required this.onCopy,
  });

  final LinkPairingInfo pairing;
  final List<String> addresses;
  final ValueChanged<String> onSelectHost;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    return _Card(
      color: toneFill(context, scheme.primary, scheme.surface, strength: .8),
      border: scheme.primary.withValues(alpha: .3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinkQrCodeView(key: const ValueKey('link-pairing-qr'), data: pairing.toUri(), size: 116),
          const SizedBox(width: Space.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.linkPairingCode, style: muted),
                SelectableText(
                  '${pairing.code.substring(0, 3)} ${pairing.code.substring(3)}',
                  key: const ValueKey('link-pairing-code'),
                  maxLines: 1,
                  style: mono(
                    context,
                    theme.textTheme.headlineMedium,
                  ).copyWith(letterSpacing: 4, fontWeight: FontWeight.w700, color: scheme.primary),
                ),
                const SizedBox(height: Space.xs),
                _PairingCountdown(expiresAt: pairing.expiresAt),
                const SizedBox(height: Space.md),
                if (addresses.length > 1)
                  AppSelect<String>(
                    key: const ValueKey('link-pairing-host'),
                    value: pairing.host,
                    options: [
                      for (final addr in addresses)
                        AppOption(
                          addr,
                          PrivacyScope.mask(context, '$addr:${pairing.port}'),
                          style: mono(context, theme.textTheme.bodySmall),
                        ),
                    ],
                    onChanged: onSelectHost,
                  )
                else
                  PrivacyRevealText('${pairing.host}:${pairing.port}', style: mono(context, muted), selectable: true),
                const SizedBox(height: Space.xs),
                TextButton.icon(
                  key: const ValueKey('link-copy-uri'),
                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: Space.sm)),
                  onPressed: onCopy,
                  icon: Icon(AppIcons.link_rounded, size: 16),
                  label: Text(l.linkCopyUri),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A draining bar and m:ss until the pairing code expires.
class _PairingCountdown extends StatefulWidget {
  const _PairingCountdown({required this.expiresAt});

  final DateTime expiresAt;

  @override
  State<_PairingCountdown> createState() => _PairingCountdownState();
}

class _PairingCountdownState extends State<_PairingCountdown> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final total = LinkHostController.pairingLifetime.inSeconds;
    final left = widget.expiresAt.difference(DateTime.now()).inSeconds.clamp(0, total);
    return Row(
      children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(Radii.pill),
            child: Container(
              height: 4,
              color: scheme.primary.withValues(alpha: .16),
              child: AnimatedFractionallySizedBox(
                duration: Motion.of(context, const Duration(seconds: 1)),
                alignment: Alignment.centerLeft,
                widthFactor: left / total,
                child: ColoredBox(color: scheme.primary),
              ),
            ),
          ),
        ),
        const SizedBox(width: Space.sm),
        Text(
          '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}',
          style: mono(context, theme.textTheme.bodySmall).copyWith(color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

enum _PeerAction { rename, pushCredentials, offerUpdate, disconnect, revoke }

/// A paired device: who it is, whether it is here, its menu, and one chip per permission.
class _PeerCard extends StatelessWidget {
  const _PeerCard({
    required this.peer,
    required this.online,
    required this.onUpdatePermissions,
    required this.onPushCredentials,
    required this.onRename,
    this.onOfferUpdate,
    required this.onDisconnect,
    required this.onRevoke,
  });

  final LinkPeer peer;
  final bool online;
  final ValueChanged<LinkPeerPermissions> onUpdatePermissions;
  final VoidCallback onPushCredentials;
  final VoidCallback onRename;
  final VoidCallback? onOfferUpdate;
  final VoidCallback onDisconnect;
  final VoidCallback onRevoke;

  void _run(_PeerAction action) {
    switch (action) {
      case _PeerAction.rename:
        onRename();
      case _PeerAction.pushCredentials:
        onPushCredentials();
      case _PeerAction.offerUpdate:
        onOfferUpdate?.call();
      case _PeerAction.disconnect:
        onDisconnect();
      case _PeerAction.revoke:
        onRevoke();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final success = BrandPalette.of(context).success;
    final p = peer.permissions;
    final phone = !peer.computer;
    final permissions = <(IconData, String, bool, LinkPeerPermissions Function(bool))>[
      if (phone) ...[
        (AppIcons.screen_share_outlined, l.linkPermMirror, p.allowMirror, (v) => p.copyWith(allowMirror: v)),
        (AppIcons.hub_outlined, l.linkPermProxy, p.allowProxy, (v) => p.copyWith(allowProxy: v)),
      ],
      (AppIcons.folder_outlined, l.files, p.allowFiles, (v) => p.copyWith(allowFiles: v)),
      if (phone) ...[
        (AppIcons.sync_rounded, l.linkPermSync, p.allowSync, (v) => p.copyWith(allowSync: v)),
        (AppIcons.verified_user_outlined, l.linkPermApproval, p.allowApproval, (v) => p.copyWith(allowApproval: v)),
        (AppIcons.auto_awesome_rounded, l.linkPermAgent, p.allowAgent, (v) => p.copyWith(allowAgent: v)),
      ],
    ];
    return _Card(
      padding: const EdgeInsets.fromLTRB(Space.md, Space.md, Space.sm, Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              AppIconBadge(
                icon: phone ? AppIcons.smartphone_rounded : AppIcons.computer,
                tone: online ? scheme.primary : null,
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(peer.label, style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 2),
                    AppStatusLabel(label: online ? l.linkOnline : l.linkOffline, color: online ? success : null),
                  ],
                ),
              ),
              AppMenuButton<_PeerAction>(
                tooltip: l.more,
                items: () => [
                  AppMenuItem(value: _PeerAction.rename, label: l.rename, icon: AppIcons.drive_file_rename_outline),
                  if (online && phone)
                    AppMenuItem(
                      value: _PeerAction.pushCredentials,
                      label: l.linkPushCredentials,
                      icon: AppIcons.key_outlined,
                    ),
                  if (onOfferUpdate != null)
                    AppMenuItem(
                      value: _PeerAction.offerUpdate,
                      label: l.linkOfferUpdate,
                      icon: AppIcons.system_update_outlined,
                    ),
                  if (online) AppMenuItem(value: _PeerAction.disconnect, label: l.linkDisconnect, icon: AppIcons.link_off),
                  if (online || onOfferUpdate != null) const AppMenuDivider(),
                  AppMenuItem(
                    value: _PeerAction.revoke,
                    label: l.linkRevoke,
                    icon: AppIcons.delete_outline,
                    destructive: true,
                  ),
                ],
                onSelected: _run,
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          Padding(
            padding: const EdgeInsets.only(right: Space.xs),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (icon, label, value, update) in permissions)
                  AppToggleChip(
                    icon: icon,
                    label: label,
                    value: value,
                    onChanged: (v) => onUpdatePermissions(update(v)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The computers this one can connect to for file transfer: saved ones, then those found on the LAN.
class _ComputersSection extends ConsumerStatefulWidget {
  const _ComputersSection({required this.onNotice});

  final void Function(String text, {bool error}) onNotice;

  @override
  ConsumerState<_ComputersSection> createState() => _ComputersSectionState();
}

class _ComputersSectionState extends ConsumerState<_ComputersSection> {
  LinkClientController get _client => ref.read(linkClientControllerProvider);

  Future<void> _run(Future<bool> attempt) async {
    final ok = await attempt;
    final error = _client.lastError;
    if (!ok && error != null && mounted) {
      widget.onNotice(linkErrorText(AppLocalizations.of(context), error), error: true);
    }
  }

  /// This computer answers its own probe while its service runs.
  List<DiscoveredDesktop> _nearby() {
    final known = {ref.read(linkHostControllerProvider).deviceId, for (final p in _client.savedDesktops) p.deviceId};
    return [
      for (final d in _client.discoveredDesktops)
        if (!known.contains(d.deviceId)) d,
    ];
  }

  Future<void> _scan() async {
    await _client.discoverLan();
    if (mounted && _nearby().isEmpty) widget.onNotice(AppLocalizations.of(context).linkNoNewComputers);
  }

  Future<void> _paste() async {
    final raw = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (!mounted) return;
    if (LinkPairingInfo.parseUri(raw) == null) {
      widget.onNotice(AppLocalizations.of(context).linkNoPairingUri, error: true);
      return;
    }
    await _run(_client.pairFromUri(raw));
  }

  Future<void> _pair(DiscoveredDesktop desktop) async {
    final code = await showAppDialog<String>(
      context: context,
      builder: (_) => DiscoveredPairDialog(desktop: desktop),
    );
    if (code == null || !mounted) return;
    await _run(_client.pair(host: desktop.address, port: desktop.port, pairingCode: code));
  }

  Future<void> _rename(LinkPeer peer) async {
    final name = await showAppDialog<String>(
      context: context,
      builder: (_) =>
          TextPromptDialog(title: AppLocalizations.of(context).rename, initial: peer.label, hint: peer.name),
    );
    if (name != null) await _client.renameDesktop(peer.deviceId, name);
  }

  void _share(bool on) {
    final binding = _client.filesBinding;
    if (binding != null) unawaited(_client.sharePhoneFiles(on, binding));
  }

  Widget _row({required bool online, required String name, required Widget detail, required List<Widget> actions}) {
    final theme = Theme.of(context);
    return Row(
      children: [
        AppIconBadge(icon: AppIcons.computer, tone: online ? theme.colorScheme.primary : null),
        const SizedBox(width: Space.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 2),
              detail,
            ],
          ),
        ),
        const SizedBox(width: Space.sm),
        ...actions,
      ],
    );
  }

  Widget _address(String? host, int? port) {
    final theme = Theme.of(context);
    return PrivacyText(
      host == null ? '' : '$host:${port ?? linkDefaultPort}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: mono(context, theme.textTheme.bodySmall).copyWith(color: theme.colorScheme.onSurfaceVariant),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final client = ref.watch(linkClientControllerProvider);
    const padding = EdgeInsets.fromLTRB(Space.md, Space.md, Space.sm, Space.md);

    Widget saved(LinkPeer peer, bool idle) {
      final online = client.connected && client.connectedDesktopId == peer.deviceId;
      final retrying = client.reconnectingDesktopId == peer.deviceId;
      return _Card(
        padding: padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _row(
              online: online,
              name: peer.label,
              detail: online
                  ? AppStatusLabel(
                      label: client.desktopSharesFiles ? l.linkOnline : l.linkPeerFilesOff,
                      color: client.desktopSharesFiles ? BrandPalette.of(context).success : null,
                    )
                  : retrying
                  ? AppStatusLabel(label: l.linkReconnecting(peer.label))
                  : _address(peer.lastAddress, peer.lastPort),
              actions: [
                if (online || retrying)
                  TextButton(
                    onPressed: online ? () => unawaited(client.disconnect()) : client.cancelReconnect,
                    child: Text(l.linkDisconnect),
                  )
                else
                  TextButton(
                    key: ValueKey('link-connect-${peer.deviceId}'),
                    onPressed: idle ? () => unawaited(_run(client.connectToPeer(peer))) : null,
                    child: Text(l.linkReconnect),
                  ),
                AppMenuButton<_PeerAction>(
                  tooltip: l.more,
                  items: () => [
                    AppMenuItem(value: _PeerAction.rename, label: l.rename, icon: AppIcons.drive_file_rename_outline),
                    AppMenuItem(
                      value: _PeerAction.revoke,
                      label: l.linkRevoke,
                      icon: AppIcons.delete_outline,
                      destructive: true,
                    ),
                  ],
                  onSelected: (action) =>
                      unawaited(action == _PeerAction.rename ? _rename(peer) : client.forgetDesktop(peer.deviceId)),
                ),
              ],
            ),
            if (online)
              _SwitchRow(
                switchKey: const ValueKey('link-share-files-switch'),
                icon: AppIcons.folder_outlined,
                title: l.linkSharePhoneFiles,
                value: client.sharesPhoneFiles,
                onChanged: _share,
              ),
          ],
        ),
      );
    }

    return ListenableBuilder(
      listenable: client,
      builder: (context, _) {
        final idle = client.status != LinkConnectionStatus.connecting;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.xs, Space.xl, 0, Space.sm),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l.linkConnectComputer,
                      style: theme.textTheme.titleSmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('link-paste-uri'),
                    tooltip: l.linkPasteUri,
                    onPressed: idle ? () => unawaited(_paste()) : null,
                    icon: Icon(AppIcons.link_rounded, size: 18),
                  ),
                  TextButton.icon(
                    key: const ValueKey('link-scan-lan'),
                    onPressed: client.discovering ? null : () => unawaited(_scan()),
                    icon: Icon(AppIcons.wifi_tethering_rounded, size: 16),
                    label: Text(client.discovering ? l.linkScanning : l.linkScanLan),
                  ),
                ],
              ),
            ),
            for (final peer in client.savedDesktops)
              Padding(
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: saved(peer, idle),
              ),
            for (final desktop in _nearby())
              Padding(
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: _Card(
                  padding: padding,
                  child: _row(
                    online: false,
                    name: desktop.name,
                    detail: _address(desktop.address, desktop.port),
                    actions: [
                      TextButton(
                        key: ValueKey('link-pair-${desktop.deviceId}'),
                        onPressed: idle ? () => unawaited(_pair(desktop)) : null,
                        child: Text(l.linkPairNow),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
