import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Simplified monochrome marks alongside the existing hand-drawn client assets.
class SupplierIcon extends StatelessWidget {
  const SupplierIcon(this.name, {super.key});
  final String name;

  @override
  Widget build(BuildContext context) {
    final paths = switch (name) {
      'openai' => [
        for (var i = 0; i < 6; i++) '<path transform="rotate(${60 * i} 12 12)" d="M12 16 6 12.5V7a5 5 0 0 1 9.4-2.4"/>',
      ].join(),
      'ollama' =>
        '<path d="M5 12C2 1 6-2 9 8q3-1 6 0c3-10 7-7 4 4q7 11-7 10T5 12Z"/>'
            '<ellipse cx="12" cy="18" rx="4" ry="3"/><path d="M8 13h.5m7 0h.5m-5 4.5h2"/>',
      _ => null,
    };
    if (paths == null) return SvgPicture.asset('assets/mcp_clients/$name.svg', width: 18, height: 18);
    return SvgPicture.string(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" stroke="black" '
      'stroke-width="1.6" fill="none" stroke-linecap="round" stroke-linejoin="round">$paths</svg>',
      width: 18,
      height: 18,
      colorFilter: ColorFilter.mode(Theme.of(context).colorScheme.onSurface, BlendMode.srcIn),
    );
  }
}
