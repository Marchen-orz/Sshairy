import 'dart:convert';

import '../features/ai/api.dart';
import '../features/connections/api.dart';
import '../features/hosts/api.dart';
import '../foundation/ids.dart';

/// A local grant follows the complete effective route, never a label or a mutable host ID alone.
List<AiTerminalHost> aiTerminalHosts(List<Host> hosts, [Map<HostId, String> systems = const {}]) {
  return [
    for (final route in aiTerminalRoutes(hosts))
      AiTerminalHost(
        route.first.id,
        route.first.label,
        routeSignature(route),
        notes: route.first.aiNotes,
        system: systems[route.first.id],
      ),
  ];
}

String routeSignature(List<Host> route) => jsonEncode(route.map(ConnectionManager.keyOf).toList());

Iterable<List<Host>> aiTerminalRoutes(List<Host> hosts) sync* {
  final byId = {
    for (final host in hosts)
      if (!host.transient) host.id: host,
  };
  for (final host in byId.values) {
    if (_route(host, byId) case final route?) yield route;
  }
}

List<Host>? _route(Host host, Map<HostId, Host> byId) {
  final seen = <HostId>{};
  final route = <Host>[];
  Host? current = host;
  while (current != null) {
    if (!seen.add(current.id) || route.length >= 8) return null;
    route.add(current);
    final jump = current.jumpHostId;
    if (jump == null) break;
    current = byId[jump];
    if (current == null) return null;
  }
  return route;
}
