enum WebDavError { auth, certificate, conflict, network, timeout, tooLarge, server, redirect }

/// Carries no server text, address or path, so it is safe to log (docs/WEBDAV_SYNC.md §6).
class WebDavException implements Exception {
  const WebDavException(this.error, {this.status, this.certificate});

  final WebDavError error;
  final int? status;

  /// The SHA-256 of a certificate the system did not trust, for the user to judge.
  final String? certificate;

  @override
  String toString() => 'WebDavException(${error.name}${status == null ? '' : ' $status'})';
}

class WebDavFile {
  const WebDavFile(this.text, this.etag);
  final String text;
  final String? etag;
}

/// The folder holding the vault; names are relative to it, such as `vault.json` or `history/`.
abstract interface class VaultRemote {
  /// Creates the folder and its `history` subfolder when missing.
  Future<void> ensureFolder();

  Future<WebDavFile?> get(String name);

  /// Returns the new ETag when the server sends one. A failed precondition is [WebDavError.conflict].
  Future<String?> put(String name, String text, {String? ifMatch, bool ifNoneMatch = false});

  Future<void> delete(String name);

  /// File names directly inside [directory] (ending in `/`).
  Future<List<String>> list(String directory);

  void close();
}
