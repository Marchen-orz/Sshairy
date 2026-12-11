import 'dart:convert';

/// A tool result exactly as the model received it, so a citation in the answer can be checked against it.
class AgentEvidence {
  AgentEvidence({
    required this.id,
    required this.executionId,
    required this.capability,
    required this.target,
    required this.collectedAt,
    required this.data,
    this.sequence = 0,
  });

  /// `E` followed by a number, unique for this app session.
  final String id;
  final String executionId, capability, target;
  final DateTime collectedAt;
  final Map<String, Object?> data;

  /// Where it was collected relative to the turn's executions; larger is later.
  final int sequence;
}

/// `[E3]`, `[E3:L12]`, `[E3:L10-14]` or `[E3:data.memory.total]`.
final evidenceCitationPattern = RegExp(
  r'\[(E[1-9][0-9]{0,5})(?::(L[1-9][0-9]{0,5}(?:-[1-9][0-9]{0,5})?|[A-Za-z_][A-Za-z0-9_]{0,63}(?:\.[A-Za-z0-9_]{1,64}){0,7}))?\]',
);

/// What a checked citation points at; [excerpt] is the cited part of the evidence.
class CitedEvidence {
  const CitedEvidence(this.evidence, this.anchor, this.excerpt);
  final AgentEvidence evidence;
  final String? anchor;
  final String excerpt;
}

const _excerptBytes = 4096;

String _bounded(String text) {
  final bytes = utf8.encode(text);
  if (bytes.length <= _excerptBytes) return text;
  return '${utf8.decode(bytes.sublist(0, _excerptBytes), allowMalformed: true).replaceAll('�', '')}…';
}

/// Null unless [id] names current evidence and [anchor], when present, lies inside it.
CitedEvidence? resolveCitation(String id, String? anchor, Map<String, AgentEvidence> evidence) {
  final found = evidence[id];
  if (found == null) return null;
  if (anchor == null) {
    final text = found.data['text'];
    return CitedEvidence(
      found,
      null,
      _bounded(text is String ? text : const JsonEncoder.withIndent('  ').convert(found.data['data'] ?? found.data)),
    );
  }
  if (anchor.startsWith('L') && RegExp(r'^L\d').hasMatch(anchor)) {
    final text = found.data['text'];
    if (text is! String) return null;
    final range = anchor.substring(1).split('-').map(int.parse).toList();
    final first = range.first, last = range.last;
    final lines = text.split('\n');
    if (last < first || last > lines.length || last - first >= 200) return null;
    return CitedEvidence(found, anchor, _bounded(lines.sublist(first - 1, last).join('\n')));
  }
  Object? value = found.data;
  for (final segment in anchor.split('.')) {
    final index = int.tryParse(segment);
    if (value is Map && value.containsKey(segment)) {
      value = value[segment];
    } else if (value is List && index != null && index >= 0 && index < value.length) {
      value = value[index];
    } else {
      return null;
    }
  }
  return CitedEvidence(
    found,
    anchor,
    _bounded(value is String ? value : const JsonEncoder.withIndent('  ').convert(value)),
  );
}
