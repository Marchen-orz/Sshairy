import '../../../foundation/secret.dart';
import 'known_keys.dart';

enum TrustChoice { reject, once, save }

class HostKeyPrompt {
  const HostKeyPrompt(this.endpoint, this.type, this.fingerprint, this.check);
  final String endpoint, type, fingerprint;
  final KeyCheck check;
}

enum SecretKind { password, passphrase, challenge, proxyPassword }

class SecretRequest {
  const SecretRequest(this.kind, {this.text = '', this.echo = false, this.canRemember = false, this.target = ''});
  final SecretKind kind;
  final String text;

  /// Who is asking, such as `user@host`; with jump hosts and proxies one attempt asks several.
  final String target;
  final bool echo, canRemember;
}

class SecretAnswer {
  const SecretAnswer(this.value, {this.remember = false});
  final Secret value;
  final bool remember;
}

enum AuthRetryMethod { password, key, keyPassword, agent }

class AuthRetryRequest {
  const AuthRetryRequest({
    required this.target,
    required this.method,
    this.keyId,
    this.keyPath,
    this.canRemember = false,
  });

  final String target;
  final AuthRetryMethod method;
  final String? keyId;
  final String? keyPath;
  final bool canRemember;
}

class AuthRetryAnswer {
  const AuthRetryAnswer({
    required this.method,
    this.password,
    this.keyId,
    this.keyPath,
    this.remember = false,
  });

  final AuthRetryMethod method;
  final Secret? password;
  final String? keyId;
  final String? keyPath;
  final bool remember;
}

/// User decisions a connection attempt waits for; returning null means the user cancelled.
abstract interface class ConnectPrompts {
  Future<TrustChoice> hostKey(HostKeyPrompt prompt);
  Future<SecretAnswer?> secret(SecretRequest request);
}

/// Interactive prompt invoked when server authentication fails, letting the user re-enter credentials or switch
/// authentication methods without leaving the connection flow.
abstract interface class AuthRetryPrompts {
  Future<AuthRetryAnswer?> retryAuth(AuthRetryRequest request);
}

/// [agent] carries the reason the system agent could not be used; an empty detail means it holds no key.
/// [algorithms] carries the ID of the hop whose server offered only legacy algorithms, or nothing when that hop
/// already allows them.
enum ConnectFailure { network, auth, hostKeyRejected, keyFile, cancelled, route, agent, algorithms }

/// [ConnectError.detail] for [ConnectFailure.auth] when the proxy, not the server, refused.
const proxyAuthDetail = 'proxy';

/// [ConnectError.detail] values for [ConnectFailure.route].
const routeLoop = 'loop', routeMissing = 'missing', routeTooLong = 'tooLong';

/// Which step of opening the connection a [ConnectFailure.network] failure stopped at.
enum ConnectStage { dns, socket, proxy, jump, timeout, tls, handshake }

class ConnectError implements Exception {
  const ConnectError(this.kind, [this.detail = '']) : stage = null;
  const ConnectError.at(this.kind, ConnectStage this.stage, [this.detail = '']);
  final ConnectFailure kind;
  final String detail;
  final ConnectStage? stage;

  @override
  String toString() => 'ConnectError(${kind.name}, $detail)';
}
