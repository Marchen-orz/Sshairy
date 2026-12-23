import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/dialog.dart';
import '../../../design/privacy.dart';
import '../../../design/side_drawer.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/device_form_factor.dart';
import '../application/hosts.dart';
import '../domain/host.dart';
import 'host_form.dart';

/// Semantic accent for an expiring-soon or expired host; null when healthy or no expiration.
Color? hostExpiryTone(BuildContext context, HostExpiryStatus status) {
  final palette = BrandPalette.of(context);
  final surface = Theme.of(context).colorScheme.surface;
  return switch (status) {
    HostExpiryStatus.expired => readableColor(palette.danger, surface, 4.5),
    HostExpiryStatus.expiringSoon => readableColor(palette.warning, surface, 4.5),
    HostExpiryStatus.none || HostExpiryStatus.active => null,
  };
}

/// Short localized badge label for an expired or expiring-soon host (second-accurate below one minute).
String? hostExpiryBadgeText(AppLocalizations l, Host host, {DateTime? now}) {
  final expiresAt = host.expiresAt;
  if (expiresAt == null) return null;
  final current = (now ?? DateTime.now()).toUtc();
  final status = hostExpiryStatus(host, now: current);
  if (status == HostExpiryStatus.expired) return l.hostExpired;
  if (status != HostExpiryStatus.expiringSoon) return null;
  final remaining = expiresAt.toUtc().difference(current);
  if (remaining.inDays >= 1) return l.hostExpiresInDays(remaining.inDays);
  if (remaining.inHours >= 1) return l.hostExpiresInHours(remaining.inHours);
  if (remaining.inMinutes >= 1) return l.hostExpiresInMinutes(remaining.inMinutes);
  final seconds = remaining.inSeconds < 1 ? 1 : remaining.inSeconds;
  return l.hostExpiresInSeconds(seconds);
}

/// Returns how often a view showing [hosts] should tick to keep expiration highlights accurate; null when idle.
Duration? hostExpiryRefreshInterval(Iterable<Host> hosts, {DateTime? now}) {
  final current = (now ?? DateTime.now()).toUtc();
  Duration? soonest;
  for (final host in hosts) {
    final expiresAt = host.expiresAt;
    if (expiresAt == null || host.transient) continue;
    final remaining = expiresAt.toUtc().difference(current);
    if (remaining <= Duration.zero) continue;
    if (soonest == null || remaining < soonest) soonest = remaining;
  }
  if (soonest == null) return null;
  if (soonest <= const Duration(minutes: 2)) return const Duration(seconds: 1);
  if (soonest <= const Duration(hours: 2)) return const Duration(seconds: 15);
  return const Duration(minutes: 1);
}

/// Result of [showHostExpiryPicker]: [value] is null when the user explicitly chose "No expiration".
typedef HostExpiryPickResult = ({DateTime? value});

/// Compact date + exact `HH:mm:ss` picker inside [AppDialog]. Returns null when cancelled.
Future<HostExpiryPickResult?> showHostExpiryPicker(BuildContext context, {DateTime? initial}) =>
    showAppDialog<HostExpiryPickResult>(
      context: context,
      builder: (_) => _HostExpiryPickerDialog(initial: initial),
    );

class _HostExpiryPickerDialog extends StatefulWidget {
  const _HostExpiryPickerDialog({this.initial});
  final DateTime? initial;

  @override
  State<_HostExpiryPickerDialog> createState() => _HostExpiryPickerDialogState();
}

class _HostExpiryPickerDialogState extends State<_HostExpiryPickerDialog> {
  late DateTime _date;
  late final TextEditingController _hour;
  late final TextEditingController _minute;
  late final TextEditingController _second;
  String? _error;

  @override
  void initState() {
    super.initState();
    final seed = widget.initial?.toLocal() ?? DateTime.now().add(const Duration(days: 30));
    _date = DateTime(seed.year, seed.month, seed.day);
    final hasInitial = widget.initial != null;
    _hour = TextEditingController(text: (hasInitial ? seed.hour : 23).toString().padLeft(2, '0'));
    _minute = TextEditingController(text: (hasInitial ? seed.minute : 59).toString().padLeft(2, '0'));
    _second = TextEditingController(text: (hasInitial ? seed.second : 59).toString().padLeft(2, '0'));
  }

  @override
  void dispose() {
    _hour.dispose();
    _minute.dispose();
    _second.dispose();
    super.dispose();
  }

  int? _readPart(TextEditingController controller, int max) {
    final text = controller.text.trim();
    if (text.isEmpty) return 0;
    final value = int.tryParse(text);
    if (value == null || value < 0 || value > max) return null;
    return value;
  }

  void _confirm() {
    final l = AppLocalizations.of(context);
    final h = _readPart(_hour, 23);
    final m = _readPart(_minute, 59);
    final s = _readPart(_second, 59);
    if (h == null || m == null || s == null) {
      setState(() => _error = l.hostExpiresInvalid);
      return;
    }
    Navigator.pop<HostExpiryPickResult>(context, (value: DateTime(_date.year, _date.month, _date.day, h, m, s)));
  }

  Widget _timeBox(TextEditingController controller, String label) => Expanded(
    child: TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      textAlign: TextAlign.center,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(2)],
      decoration: InputDecoration(labelText: label, isDense: true),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: (_) => _confirm(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AppDialog(
      width: 360,
      title: Text(l.hostExpiresAt),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            CalendarDatePicker(
              initialDate: _date,
              firstDate: DateTime(2000),
              lastDate: DateTime(2100, 12, 31),
              onDateChanged: (d) => setState(() => _date = d),
            ),
            const SizedBox(height: Space.sm),
            Row(
              children: [
                _timeBox(_hour, l.hostExpiresHour),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: Space.xs),
                  child: Text(':'),
                ),
                _timeBox(_minute, l.hostExpiresMinute),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: Space.xs),
                  child: Text(':'),
                ),
                _timeBox(_second, l.hostExpiresSecond),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: Space.sm),
              Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop<HostExpiryPickResult>(context, (value: null)),
          child: Text(l.hostExpiresNever),
        ),
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: _confirm, child: Text(l.save)),
      ],
    );
  }
}

/// One quiet line above the host list counting due hosts; opens the full list.
class HostExpirySummary extends StatelessWidget {
  const HostExpirySummary({super.key, required this.hosts, this.now});

  final List<Host> hosts;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    if (hosts.isEmpty) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final current = now ?? DateTime.now();
    final expired = hosts.where((h) => hostExpiryStatus(h, now: current) == HostExpiryStatus.expired).length;
    final expiring = hosts.length - expired;
    final text = expired > 0 && expiring > 0
        ? l.hostExpiryBannerBoth(expired, expiring)
        : expired > 0
        ? l.hostExpiryBannerExpired(expired)
        : l.hostExpiryBannerExpiring(expiring);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Align(
      alignment: Alignment.centerLeft,
      child: InkWell(
        key: const ValueKey('host-expiry-summary'),
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: () => _showHostExpiryList(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: Space.xs),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(text, style: theme.textTheme.bodySmall?.copyWith(color: muted)),
              ),
              const SizedBox(width: Space.xs),
              Icon(AppIcons.chevron_right, size: 14, color: muted),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _showHostExpiryList(BuildContext context, {DateTime Function()? now}) => showAppDialog<void>(
  context: context,
  builder: (_) => _HostExpiryReminderDialog(now: now),
);

/// Shows the due-host list once on startup when any host is expired or expiring soon.
class HostExpiryReminderHost extends ConsumerStatefulWidget {
  const HostExpiryReminderHost({super.key, required this.child, this.enabled = true, this.now});

  final Widget child;
  final bool enabled;
  final DateTime Function()? now;

  @override
  ConsumerState<HostExpiryReminderHost> createState() => _HostExpiryReminderHostState();
}

class _HostExpiryReminderHostState extends ConsumerState<HostExpiryReminderHost> {
  var _shown = false;

  @override
  void initState() {
    super.initState();
    if (!widget.enabled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  Future<void> _check() async {
    if (_shown || !mounted) return;
    final current = widget.now?.call() ?? DateTime.now();
    final due = hostsNeedingRenewal(ref.read(hostsProvider), now: current);
    if (due.isEmpty) return;
    _shown = true;
    await _showHostExpiryList(context, now: widget.now);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _HostExpiryReminderDialog extends ConsumerWidget {
  const _HostExpiryReminderDialog({this.now});
  final DateTime Function()? now;

  void _editHost(BuildContext context, Host host) {
    if (isDesktopPlatform) {
      unawaited(showSideDrawer<void>(context, (_) => HostForm(host: host)));
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        appPageRoute<void>(
          context,
          builder: (_) => Scaffold(
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                child: HostForm(host: host),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final current = now?.call() ?? DateTime.now();
    final due = hostsNeedingRenewal(ref.watch(hostsProvider), now: current);
    return AppDialog(
      width: 400,
      title: Text(l.hostExpiryReminderTitle),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final host in due) _ReminderRow(host: host, now: current, onTap: () => _editHost(context, host)),
            ],
          ),
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(l.close))],
    );
  }
}

class _ReminderRow extends StatelessWidget {
  const _ReminderRow({required this.host, required this.now, required this.onTap});

  final Host host;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final small = theme.textTheme.bodySmall;
    return InkWell(
      borderRadius: BorderRadius.circular(Radii.control),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Space.sm),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  PrivacyText(
                    host.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurface),
                  ),
                  Text(formatHostExpiry(host.expiresAt!), style: small?.copyWith(color: muted)),
                ],
              ),
            ),
            const SizedBox(width: Space.md),
            Text(
              hostExpiryBadgeText(l, host, now: now) ?? '',
              style: small?.copyWith(color: hostExpiryTone(context, hostExpiryStatus(host, now: now))),
            ),
            const SizedBox(width: Space.xs),
            Icon(AppIcons.chevron_right, size: 16, color: muted),
          ],
        ),
      ),
    );
  }
}
