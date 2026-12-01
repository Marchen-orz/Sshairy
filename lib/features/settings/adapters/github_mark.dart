import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// The GitHub mark in [color]; the surrounding button provides the accessible name.
class GithubMark extends StatelessWidget {
  const GithubMark({super.key, required this.color, this.size = 18});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => SvgPicture.asset(
    'assets/links/github.svg',
    width: size,
    height: size,
    colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
    excludeFromSemantics: true,
  );
}
