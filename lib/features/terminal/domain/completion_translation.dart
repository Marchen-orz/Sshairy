import '../../../foundation/cancellation.dart';

abstract interface class CompletionTranslationEngine {
  /// Cancellation must release the underlying request, including its response stream.
  Future<String?> translate(String original, String target, CancellationToken cancel);
  void dispose();
}

/// Where a translation request failed; classified from exception types and status codes only.
enum TranslationFailureKind { timeout, dns, network, tls, httpClient, httpServer, quota, response, configuration }

class CompletionTranslationFailure implements Exception {
  const CompletionTranslationFailure({this.quotaExceeded = false, this._kind});
  final bool quotaExceeded;
  final TranslationFailureKind? _kind;

  TranslationFailureKind get kind =>
      _kind ?? (quotaExceeded ? TranslationFailureKind.quota : TranslationFailureKind.response);
}
