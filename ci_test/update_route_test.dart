import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/application/updates.dart';
import 'package:sshairy/features/settings/settings.dart';

class _Feed implements ReleaseSource {
  _Feed(this.version, {this.delay = Duration.zero, this.fails = false});

  final String? version;
  final Duration delay;
  final bool fails;
  var calls = 0;

  @override
  Future<List<ReleaseNote>> fetch() async {
    calls++;
    await Future<void>.delayed(delay);
    if (fails) throw StateError('unreachable');
    return [if (version != null) ReleaseNote(version: version!, title: version!, notes: '', url: 'u-$hashCode')];
  }
}

RoutedReleaseSource _route(UpdateRoute route, _Feed github, _Feed mirror, {Duration? grace}) => RoutedReleaseSource(
  github: github,
  mirror: mirror,
  route: () => route,
  grace: grace ?? const Duration(milliseconds: 80),
);

void main() {
  const slow = Duration(milliseconds: 40);

  test('a fixed route asks only its own source', () async {
    final github = _Feed('9.0.0'), mirror = _Feed('9.0.1');
    expect((await _route(UpdateRoute.github, github, mirror).fetch()).single.version, '9.0.0');
    expect((await _route(UpdateRoute.mirror, github, mirror).fetch()).single.version, '9.0.1');
    expect([github.calls, mirror.calls], [1, 1]);
  });

  test('auto skips a source that fails', () async {
    final down = _Feed(null, fails: true), up = _Feed('9.0.0', delay: slow);
    expect((await _route(UpdateRoute.auto, down, up).fetch()).single.version, '9.0.0');
    expect((await _route(UpdateRoute.auto, up, down).fetch()).single.version, '9.0.0');
  });

  test('auto fails when no source answers', () async {
    final a = _Feed(null, fails: true), b = _Feed(null, fails: true);
    await expectLater(_route(UpdateRoute.auto, a, b).fetch(), throwsA(isA<Object>()));
  });

  test('auto takes the quicker answer when both have the same version', () async {
    final github = _Feed('9.0.0', delay: slow), mirror = _Feed('9.0.0');
    final result = await _route(UpdateRoute.auto, github, mirror).fetch();
    expect(result.single.url, 'u-${mirror.hashCode}');
  });

  test('auto prefers the newer release over the quicker answer', () async {
    final github = _Feed('9.0.2', delay: slow), mirror = _Feed('9.0.1');
    expect((await _route(UpdateRoute.auto, github, mirror).fetch()).single.version, '9.0.2');
  });

  test('auto does not wait longer than the grace period for the second source', () async {
    final github = _Feed('9.0.2', delay: const Duration(seconds: 3)), mirror = _Feed('9.0.1');
    final watch = Stopwatch()..start();
    expect((await _route(UpdateRoute.auto, github, mirror).fetch()).single.version, '9.0.1');
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });
}
