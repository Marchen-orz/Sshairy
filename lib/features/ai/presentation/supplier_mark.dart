import 'package:flutter/material.dart';

import '../../../design/theme.dart';
import '../adapters/supplier_icon.dart';
import '../domain/model_profile.dart';

enum SupplierPreset {
  openAI('OpenAI', 'https://api.openai.com/v1'),
  anthropic('Anthropic', 'https://api.anthropic.com/v1', ModelProtocol.anthropic),
  deepSeek('DeepSeek', 'https://api.deepseek.com/v1'),
  ollama('Ollama', 'http://localhost:11434/v1');

  const SupplierPreset(this.label, this.endpoint, [this.protocol = ModelProtocol.openai]);
  final String label, endpoint;
  final ModelProtocol protocol;
}

class SupplierMark extends StatelessWidget {
  const SupplierMark(this.endpoint, {super.key});

  final String endpoint;

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(endpoint)?.host;
    return switch (host) {
      'api.anthropic.com' => const SupplierIcon('claude'),
      'api.deepseek.com' => const SupplierIcon('deepseek'),
      'api.openai.com' => const SupplierIcon('openai'),
      'localhost' || '127.0.0.1' when Uri.parse(endpoint).port == 11434 => const SupplierIcon('ollama'),
      _ => Icon(AppIcons.dns_outlined, size: 18),
    };
  }
}
