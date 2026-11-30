import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../domain/remote.dart';
import 'vault_crypto.dart' show certificateFingerprint;

const maxWebDavBytes = 32 * 1024 * 1024;

/// The few WebDAV calls the vault needs, against one folder (docs/WEBDAV_SYNC.md §6).
class WebDavClient implements VaultRemote {
  WebDavClient({
    required Uri base,
    required List<String> folder,
    required String username,
    required String password,
    this.pinnedCertificate,
    HttpClient Function()? clientFactory,
    this.requestTimeout = const Duration(seconds: 60),
  }) : _folder = _join(base, folder),
       _authorization = username.isEmpty ? null : 'Basic ${base64.encode(utf8.encode('$username:$password'))}',
       _client = (clientFactory ?? HttpClient.new)() {
    _client
      ..connectionTimeout = const Duration(seconds: 20)
      ..badCertificateCallback = (cert, _, _) {
        final fingerprint = certificateFingerprint(cert.der);
        _untrusted = fingerprint;
        return fingerprint == pinnedCertificate;
      };
  }

  final Uri _folder;
  final String? _authorization;
  final HttpClient _client;
  final String? pinnedCertificate;
  final Duration requestTimeout;
  String? _untrusted;

  static Uri _join(Uri base, List<String> folder) {
    final segments = [...base.pathSegments.where((s) => s.isNotEmpty), ...folder];
    return base.replace(pathSegments: [...segments, '']);
  }

  Uri _at(String name) => _folder.resolve(name.split('/').map(Uri.encodeComponent).join('/'));

  @override
  void close() => _client.close(force: true);

  @override
  Future<void> ensureFolder() async {
    if (await _exists(_folder)) {
      if (!await _exists(_at('history/'))) await _mkcol(_at('history/'));
      return;
    }
    // Create each missing level from the top; servers refuse MKCOL under a missing parent.
    final segments = _folder.pathSegments.where((s) => s.isNotEmpty).toList();
    for (var i = 1; i <= segments.length; i++) {
      final uri = _folder.replace(pathSegments: [...segments.take(i), '']);
      if (!await _exists(uri)) await _mkcol(uri);
    }
    await _mkcol(_at('history/'));
  }

  @override
  Future<WebDavFile?> get(String name) async {
    final response = await _send('GET', _at(name));
    if (response.status == HttpStatus.notFound) return null;
    _expect(response, const {HttpStatus.ok});
    try {
      return WebDavFile(utf8.decode(response.body), response.etag);
    } on FormatException {
      throw const WebDavException(WebDavError.server);
    }
  }

  @override
  Future<String?> put(String name, String text, {String? ifMatch, bool ifNoneMatch = false}) async {
    final body = utf8.encode(text);
    if (body.length > maxWebDavBytes) throw const WebDavException(WebDavError.tooLarge);
    final response = await _send(
      'PUT',
      _at(name),
      body: body,
      headers: {
        HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
        HttpHeaders.ifMatchHeader: ?ifMatch,
        if (ifNoneMatch) HttpHeaders.ifNoneMatchHeader: '*',
      },
    );
    _expect(response, const {HttpStatus.ok, HttpStatus.created, HttpStatus.noContent});
    return response.etag;
  }

  @override
  Future<void> delete(String name) async {
    final response = await _send('DELETE', _at(name));
    if (response.status == HttpStatus.notFound) return;
    _expect(response, const {HttpStatus.ok, HttpStatus.noContent, HttpStatus.accepted});
  }

  @override
  Future<List<String>> list(String directory) async {
    final uri = _at(directory);
    final response = await _send(
      'PROPFIND',
      uri,
      headers: {'Depth': '1', HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8'},
      body: utf8.encode(_propfind),
    );
    if (response.status == HttpStatus.notFound) return const [];
    _expect(response, const {207});
    final names = <String>[];
    final text = utf8.decode(response.body, allowMalformed: true);
    for (final match in RegExp(r'<(?:[\w-]+:)?href[^>]*>([^<]*)</(?:[\w-]+:)?href>').allMatches(text)) {
      final raw = match.group(1)!.trim();
      final path = Uri.decodeFull(Uri.tryParse(_unescape(raw))?.path ?? '');
      final segments = path.split('/').where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty || path.endsWith('/')) continue;
      names.add(segments.last);
    }
    return names;
  }

  static const _propfind =
      '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop>'
      '</d:propfind>';

  static String _unescape(String xml) => xml
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");

  Future<bool> _exists(Uri uri) async {
    final response = await _send(
      'PROPFIND',
      uri,
      headers: {'Depth': '0', HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8'},
      body: utf8.encode(_propfind),
    );
    if (response.status == HttpStatus.notFound) return false;
    _expect(response, const {207, HttpStatus.ok});
    return true;
  }

  Future<void> _mkcol(Uri uri) async {
    final response = await _send('MKCOL', uri);
    // 405: it already exists.
    _expect(response, const {HttpStatus.created, HttpStatus.ok, HttpStatus.methodNotAllowed});
  }

  void _expect(_Response response, Set<int> ok) {
    if (ok.contains(response.status)) return;
    throw WebDavException(switch (response.status) {
      HttpStatus.unauthorized || HttpStatus.forbidden => WebDavError.auth,
      HttpStatus.preconditionFailed => WebDavError.conflict,
      HttpStatus.requestEntityTooLarge || HttpStatus.insufficientStorage => WebDavError.tooLarge,
      >= 300 && < 400 => WebDavError.redirect,
      _ => WebDavError.server,
    }, status: response.status);
  }

  Future<_Response> _send(String method, Uri uri, {List<int>? body, Map<String, String> headers = const {}}) async {
    _untrusted = null;
    try {
      return await _exchange(method, uri, body, headers).timeout(requestTimeout);
    } on WebDavException {
      rethrow;
    } on TimeoutException {
      throw const WebDavException(WebDavError.timeout);
    } on HandshakeException {
      throw WebDavException(WebDavError.certificate, certificate: _untrusted);
    } on TlsException {
      throw WebDavException(WebDavError.certificate, certificate: _untrusted);
    } on SocketException {
      throw const WebDavException(WebDavError.network);
    } on HttpException {
      throw const WebDavException(WebDavError.network);
    }
  }

  Future<_Response> _exchange(String method, Uri uri, List<int>? body, Map<String, String> headers) async {
    final request = await _client.openUrl(method, uri);
    // Credentials go only to the configured origin, so redirects are never followed.
    request.followRedirects = false;
    request.persistentConnection = true;
    if (_authorization != null) request.headers.set(HttpHeaders.authorizationHeader, _authorization);
    headers.forEach(request.headers.set);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    } else {
      request.contentLength = 0;
    }
    final response = await request.close();
    // A pinned certificate is the only one accepted, even when the system would trust another.
    if (uri.scheme == 'https' && pinnedCertificate != null) {
      final der = response.certificate?.der;
      final fingerprint = der == null ? null : certificateFingerprint(der);
      if (fingerprint != pinnedCertificate) {
        await response.drain<void>().catchError((Object _) {});
        throw WebDavException(WebDavError.certificate, certificate: fingerprint);
      }
    }
    if (response.contentLength > maxWebDavBytes) {
      await response.drain<void>().catchError((Object _) {});
      throw const WebDavException(WebDavError.tooLarge);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
      if (bytes.length > maxWebDavBytes) throw const WebDavException(WebDavError.tooLarge);
    }
    return _Response(response.statusCode, bytes.takeBytes(), response.headers.value(HttpHeaders.etagHeader));
  }
}

class _Response {
  const _Response(this.status, this.body, this.etag);
  final int status;
  final Uint8List body;
  final String? etag;
}
