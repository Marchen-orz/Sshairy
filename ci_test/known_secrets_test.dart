import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/terminal/api.dart' show terminalAiSensitiveText;
import 'package:sshairy/foundation/known_secrets.dart';
import 'package:sshairy/foundation/secret.dart';

void main() {
  tearDown(knownSecrets.clear);

  test('a secret used to authenticate is withheld from AI-bound text until it expires', () {
    var now = DateTime.utc(2026, 12, 11);
    final secrets = KnownSecrets(capacity: 2, now: () => now);
    secrets.remember('hunter2-long');
    expect(secrets.foundIn('echo hunter2-long > /tmp/x'), isTrue);
    expect(secrets.foundIn('nothing to see'), isFalse);
    now = now.add(const Duration(minutes: 61));
    expect(secrets.foundIn('echo hunter2-long'), isFalse);
  });

  test('short values are ignored and the oldest entry leaves when full', () {
    final secrets = KnownSecrets(capacity: 2);
    secrets.remember('abc');
    expect(secrets.foundIn('abc abc abc'), isFalse);
    secrets
      ..remember('first-secret')
      ..remember('second-secret')
      ..remember('third-secret');
    expect(secrets.foundIn('first-secret'), isFalse);
    expect(secrets.foundIn('second-secret third-secret'), isTrue);
  });

  test('only use, not reveal, registers the value for the shared filter', () {
    const secret = Secret('Pa55-w0rd-xyz');
    secret.reveal();
    expect(terminalAiSensitiveText('login Pa55-w0rd-xyz'), isFalse);
    expect(secret.use(), 'Pa55-w0rd-xyz');
    expect(terminalAiSensitiveText('login Pa55-w0rd-xyz'), isTrue);
    expect(terminalAiSensitiveText('an ordinary line'), isFalse);
  });
}
