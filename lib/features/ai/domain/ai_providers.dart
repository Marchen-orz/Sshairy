import 'model_profile.dart';

/// The configured model anchors credentials for all models on this one service.
class AiSupplier {
  const AiSupplier(this.profile, [this.name = '']);

  final ModelProfile profile;
  final String name;

  String get label => name.isEmpty ? Uri.parse(profile.endpoint).authority : name;
}

class AiProviders {
  AiProviders(Iterable<AiSupplier> values, {this.agent = 0, this.inline = 0, this.completion = 0, this.review = 0})
    : items = List.unmodifiable(values) {
    if (items.isEmpty ||
        items.length > limit ||
        [agent, inline, completion, review].any((i) => i < 0 || i >= items.length) ||
        items.map((s) => s.profile.destination).toSet().length != items.length ||
        items.any((s) => !validName(s.name))) {
      throw const FormatException('invalid AI providers');
    }
  }

  static const limit = 64;
  static bool validName(String name) =>
      name.length <= 80 && name == name.trim() && !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(name);

  final List<AiSupplier> items;
  final int agent, inline, completion, review;
  ModelProfile get profile => items[agent].profile;

  int indexOf(ModelProfile profile) => items.indexWhere((s) => s.profile.destination == profile.destination);

  AiProviders? without(int index) {
    final remaining = [...items]..removeAt(index);
    if (remaining.isEmpty) return null;
    int shift(int i) => i > index ? i - 1 : i;
    final fallback = agent == index ? 0 : shift(agent);
    int redirect(int i) => i == index ? fallback : shift(i);
    return AiProviders(
      remaining,
      agent: fallback,
      inline: redirect(inline),
      completion: redirect(completion),
      review: redirect(review),
    );
  }

  String label(int index) {
    final item = items[index];
    if (!items.asMap().entries.any((e) => e.key != index && e.value.label == item.label)) return item.label;
    return '${item.label} · ${item.profile.protocol.name} ${item.profile.endpoint}';
  }

  // The agent's profile already lives at the top level of ai.json.
  Map<String, Object?> toJson() => {
    'agent': agent,
    'inline': inline,
    'completion': completion,
    'review': review,
    'items': [
      for (final (i, s) in items.indexed) {'name': s.name, if (i != agent) 'profile': s.profile.toJson()},
    ],
  };

  static AiProviders? decode(Object? raw, ModelProfile? profile) {
    if (raw == null) return null;
    const fields = {'agent', 'inline', 'completion', 'review', 'items'};
    if (profile == null ||
        raw is! Map ||
        raw.length != fields.length ||
        !raw.keys.every(fields.contains) ||
        raw['items'] is! List ||
        (raw['items'] as List).length > limit ||
        ['agent', 'inline', 'completion', 'review'].any((key) => raw[key] is! int)) {
      throw const FormatException('invalid AI providers');
    }
    final items = <AiSupplier>[];
    for (final item in raw['items'] as List) {
      final primary = items.length == raw['agent'];
      if (item is! Map ||
          item['name'] is! String ||
          item.length != (primary ? 1 : 2) ||
          (!primary && item['profile'] is! Map<String, Object?>)) {
        throw const FormatException('invalid AI provider');
      }
      items.add(
        AiSupplier(
          primary ? profile : ModelProfile.fromJson(item['profile'] as Map<String, Object?>),
          item['name'] as String,
        ),
      );
    }
    return AiProviders(
      items,
      agent: raw['agent'] as int,
      inline: raw['inline'] as int,
      completion: raw['completion'] as int,
      review: raw['review'] as int,
    );
  }
}
