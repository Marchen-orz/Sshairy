import '../../../foundation/cancellation.dart';
import '../domain/known_keys.dart';
import '../domain/prompts.dart';

/// Wraps [inner] with cancellation and timeout guards; preserves [AuthRetryPrompts] only when [inner] supports it.
AttemptPrompts createAttemptPrompts(ConnectPrompts inner, CancellationToken cancel) => inner is AuthRetryPrompts
    ? _RetryAttemptPrompts(inner, inner as AuthRetryPrompts, cancel)
    : AttemptPrompts(inner, cancel);

/// Prompts belong to one dial, even when the client's authentication callbacks outlive it.
class AttemptPrompts implements ConnectPrompts {
  AttemptPrompts(this._inner, this._cancel);

  ConnectPrompts? _inner;
  final CancellationToken _cancel;
  (String, String, String)? _acceptedOnce;

  void detach() => _inner = null;

  (String, String, String) _key(HostKeyPrompt prompt) => (prompt.endpoint, prompt.type, prompt.fingerprint);

  @override
  Future<TrustChoice> hostKey(HostKeyPrompt prompt) async {
    if (_cancel.isCancelled) return TrustChoice.reject;
    if (prompt.check is KeyUnknown && _acceptedOnce == _key(prompt)) return TrustChoice.once;
    final inner = _inner;
    if (inner == null) return TrustChoice.reject;
    final choice = await Future.any([inner.hostKey(prompt), _cancel.whenCancelled.then((_) => TrustChoice.reject)])
        .timeout(const Duration(seconds: 120), onTimeout: () => TrustChoice.reject);
    if (_cancel.isCancelled || !identical(_inner, inner)) return TrustChoice.reject;
    if (choice == TrustChoice.once && prompt.check is KeyUnknown) _acceptedOnce = _key(prompt);
    return choice;
  }

  @override
  Future<SecretAnswer?> secret(SecretRequest request) async {
    final inner = _inner;
    if (_cancel.isCancelled || inner == null) return null;
    final answer = await Future.any([inner.secret(request), _cancel.whenCancelled.then<SecretAnswer?>((_) => null)])
        .timeout(const Duration(seconds: 120), onTimeout: () => null);
    return _cancel.isCancelled || !identical(_inner, inner) ? null : answer;
  }
}

class _RetryAttemptPrompts extends AttemptPrompts implements AuthRetryPrompts {
  _RetryAttemptPrompts(super.inner, this._retry, super.cancel);

  AuthRetryPrompts? _retry;

  @override
  void detach() {
    _retry = null;
    super.detach();
  }

  @override
  Future<AuthRetryAnswer?> retryAuth(AuthRetryRequest request) async {
    final retry = _retry;
    if (_cancel.isCancelled || retry == null) return null;
    final answer = await Future.any([
      retry.retryAuth(request),
      _cancel.whenCancelled.then<AuthRetryAnswer?>((_) => null),
    ]).timeout(const Duration(seconds: 120), onTimeout: () => null);
    return _cancel.isCancelled || !identical(_retry, retry) ? null : answer;
  }
}
