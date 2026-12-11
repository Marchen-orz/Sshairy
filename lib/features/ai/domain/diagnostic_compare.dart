/// Templates whose results can be compared field by field across hosts.
const comparableDiagnosticTemplates = {'systemSummary', 'storageCapacity', 'listeningPorts', 'serviceStates'};

/// Flattens one template result into comparable fields; text values compare exactly, numbers within a tolerance.
Map<String, Object> diagnosticFields(String template, Map<String, Object?> data) {
  final fields = <String, Object>{};
  void put(String key, Object? value) {
    if (value is String || value is num) fields[key] = value!;
  }

  switch (template) {
    case 'systemSummary':
      for (final key in const ['system', 'kernel', 'architecture', 'uptimeSeconds']) {
        put(key, data[key]);
      }
      if (data['load'] case final List load when load.length == 3) {
        for (final (index, name) in const ['load1', 'load5', 'load15'].indexed) {
          put(name, load[index]);
        }
      }
      if (data['memory'] case final Map memory) {
        for (final key in const ['totalKib', 'availableKib', 'swapTotalKib', 'swapFreeKib']) {
          put('memory.$key', memory[key]);
        }
        if ((memory['totalKib'], memory['availableKib']) case (final num total, final num available) when total > 0) {
          fields['memory.availablePercent'] = (available * 1000 / total).round() / 10;
        }
      }
    case 'storageCapacity':
      for (final entry in data['filesystems'] as List? ?? const []) {
        if (entry is! Map || entry['mount'] is! String) continue;
        final mount = 'mount:${entry['mount']}';
        put('$mount.filesystemType', entry['filesystemType']);
        put('$mount.totalKib', entry['totalKib']);
        put('$mount.availableKib', entry['availableKib']);
        if ((entry['totalKib'], entry['usedKib']) case (final num total, final num used) when total > 0) {
          fields['$mount.usedPercent'] = (used * 1000 / total).round() / 10;
        }
      }
    case 'listeningPorts':
      for (final entry in data['listeners'] as List? ?? const []) {
        if (entry is Map) fields['listen:${entry['protocol']} ${entry['address']}:${entry['port']}'] = 'listening';
      }
    case 'serviceStates':
      for (final entry in data['services'] as List? ?? const []) {
        if (entry is Map && entry['name'] is String) {
          fields['service:${entry['name']}'] = '${entry['activeState']}/${entry['subState']}';
        }
      }
  }
  return fields;
}

bool _differs(String field, Object? baseline, Object? other) {
  if (baseline is num && other is num) {
    if (field.endsWith('Percent')) return (baseline - other).abs() >= 10;
    final scale = baseline.abs() > other.abs() ? baseline.abs() : other.abs();
    return scale > 0 && (baseline - other).abs() / scale >= 0.1;
  }
  return baseline != other;
}

/// Differences of every other result against [baseline]; deterministic, sorted by field.
Map<String, Object?> compareDiagnostics(String template, String baseline, Map<String, Map<String, Object?>> results) {
  final flat = {for (final MapEntry(:key, :value) in results.entries) key: diagnosticFields(template, value)};
  final base = flat[baseline]!;
  final others = flat.keys.where((key) => key != baseline).toList();
  final names = {for (final fields in flat.values) ...fields.keys}.toList()..sort();
  final differences = <Map<String, Object?>>[];
  for (final name in names) {
    final values = {for (final other in others) other: flat[other]![name]};
    if (!base.containsKey(name) || values.values.any((value) => value == null || _differs(name, base[name], value))) {
      differences.add({
        'field': name,
        'baseline': base[name] ?? 'missing',
        'others': {for (final MapEntry(:key, :value) in values.entries) key: value ?? 'missing'},
      });
    }
  }
  String? field(String id, String key) => results[id]?[key] is String ? results[id]![key] as String : null;
  final comparable =
      template != 'systemSummary' ||
      others.every(
        (other) =>
            field(other, 'system') == field(baseline, 'system') &&
            field(other, 'architecture') == field(baseline, 'architecture'),
      );
  return {'comparable': comparable, 'differences': differences};
}
