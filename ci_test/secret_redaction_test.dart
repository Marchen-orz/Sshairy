import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/foundation/known_secrets.dart';
import 'package:sshairy/foundation/secret_redaction.dart';

void main() {
  tearDown(() {
    SecretFilter.enabled = true;
    knownSecrets.clear();
  });

  String redact(String text) => redactSecrets(text).text;

  test('masks only the secret values and keeps the surrounding text', () {
    expect(redact('DB_PASSWORD=hunter2\nPORT=8001'), 'DB_PASSWORD=[REDACTED]\nPORT=8001');
    expect(redact('{"api_key": "abc123xyz", "name": "demo"}'), '{"api_key": "[REDACTED]", "name": "demo"}');
    expect(redact("secretKey: 'q9w8e7r6'"), "secretKey: '[REDACTED]'");
    expect(redact('curl -H "Authorization: Bearer abcdefgh12345"'), 'curl -H "Authorization: Bearer [REDACTED]"');
    expect(redact('postgres://app:p4ss@db:5432/x'), 'postgres://app:[REDACTED]@db:5432/x');
    expect(redact('mysql --password=s3cret -h db'), 'mysql --password=[REDACTED] -h db');
    expect(redact('key sk-proj-abcdefghijklmnopqrstuvwx'), 'key [REDACTED]');
  });

  test('leaves code, types, references and prose readable', () {
    const code = '''
token: string;
password = os.getenv("DB_PASSWORD")
token = request.headers.get("x-token")
max_tokens=1000
tokenizer = load()
if not token: raise ValueError("Invalid token")
password: \${DB_PASSWORD}
README: the token is read from the environment''';
    expect(redactSecrets(code).count, 0);
    expect(redact(code), code);
  });

  test('collapses a private key block and keeps the lines around it', () {
    final result = redactSecrets(
      'before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIB\nAAKCAQEA\n-----END RSA PRIVATE KEY-----\nafter',
    );
    expect(result.text, 'before\n-----BEGIN RSA PRIVATE KEY-----\n[REDACTED]\n-----END RSA PRIVATE KEY-----\nafter');
    expect(result.count, 1);
    expect(redact('if line.startswith("-----BEGIN RSA PRIVATE KEY-----"):'), contains('startswith'));
  });

  test('off keeps heuristic matches but still masks secrets the app used', () {
    knownSecrets.remember('my-ssh-password');
    SecretFilter.enabled = false;
    expect(redact('PASSWORD=hunter2 my-ssh-password'), 'PASSWORD=hunter2 [REDACTED]');
  });
}
