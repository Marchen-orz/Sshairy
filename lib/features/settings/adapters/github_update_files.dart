import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../foundation/app_info.dart';
import '../../../foundation/cancellation.dart';
import '../../../foundation/file_system.dart';
import '../application/updates.dart';
import '../settings.dart';

enum _Origin { github, mirror }

/// A read-only Link mount for public releases or one predownloaded update. Releases come from where the computer's
/// "update route" setting says (GitHub or the mirror); with auto, the answer for the release list picks the origin
/// that the packages are then read from.
class GithubUpdateFiles implements FileSystem {
  GithubUpdateFiles(
    CancellationToken lifetime, {
    HttpClient Function()? clientFactory,
    UpdateRoute Function()? route,
  }) : _client = (clientFactory ?? HttpClient.new)()..connectionTimeout = _timeout,
       _route = route ?? (() => UpdateRoute.github),
       _staged = null {
    unawaited(lifetime.whenCancelled.then((_) => close()));
  }

  GithubUpdateFiles.staged(AndroidUpdatePackage package, String path, String sha256)
    : _staged = (package: package, file: File(path), sha256: sha256),
      _route = (() => UpdateRoute.github),
      _client = null;

  static const _timeout = Duration(seconds: 15);
  static final _path = RegExp(r'^/(\d{1,6}\.\d{1,6}\.\d{1,6})/([A-Za-z0-9_.-]+)$');

  final HttpClient? _client;
  final UpdateRoute Function() _route;
  final ({AndroidUpdatePackage package, File file, String sha256})? _staged;
  _Origin? _origin;

  bool _contains(String path) => switch (_staged) {
    final staged? => path == staged.package.path || path == staged.package.checksumsPath,
    null => path == releaseFeedPath || _asset(path) != null,
  };

  /// The package or checksum file a path names, as its version, name and size limit.
  static ({String version, String name, int limit})? _asset(String path) {
    final match = _path.firstMatch(path);
    if (match == null || match.end != path.length) return null;
    final version = match[1]!, name = match[2]!;
    final checksums = name == 'SHA256SUMS';
    if (!checksums && !androidReleaseAbis.any((abi) => name == 'sshairy-$version-android-$abi.apk')) return null;
    return (version: version, name: name, limit: checksums ? 64 * 1024 : maxUpdateApkBytes);
  }

  _Origin get _assetOrigin => _origin ?? (_route() == UpdateRoute.mirror ? _Origin.mirror : _Origin.github);

  @override
  PathStyle get style => PathStyle.posix;
  @override
  bool get canReplace => false;
  @override
  bool get canChmod => false;

  @override
  Future<String> home() async => '/';

  @override
  Future<String> resolve(String path) async {
    if (path != '/' && !_contains(path)) throw const FsError(FsFailure.notFound);
    return path;
  }

  @override
  Future<FileEntry?> stat(String path) async => path == '/'
      ? const FileEntry('/', FileKind.directory)
      : _contains(path)
      ? FileEntry(style.name(path), FileKind.file)
      : null;

  @override
  Stream<Uint8List> read(String path, {int offset = 0}) async* {
    if (offset != 0 || !_contains(path)) throw const FsError(FsFailure.permission);
    if (_staged case final staged?) {
      if (path == staged.package.checksumsPath) {
        yield utf8.encode('${staged.sha256}  ${staged.package.name}\n');
      } else {
        await for (final chunk in staged.file.openRead()) {
          yield chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        }
      }
      return;
    }
    if (path == releaseFeedPath) {
      yield await _readFeed();
      return;
    }
    final asset = _asset(path)!;
    final url = switch (_assetOrigin) {
      _Origin.github => Uri.https(
        'github.com',
        '/Marchen-orz/Sshairy/releases/download/v${asset.version}/${asset.name}',
      ),
      _Origin.mirror => Uri.parse(mirrorAssetUrl(asset.version, asset.name)),
    };
    yield* _get(url, asset.limit);
  }

  Future<Uint8List> _readFeed() async {
    Future<(_Origin, Uint8List)> from(_Origin origin) async {
      final url = Uri.parse(origin == _Origin.github ? releaseFeedUrl : mirrorFeedUrl);
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in _get(url, GithubReleaseSource.maxResponseBytes, feed: true)) {
        bytes.add(chunk);
      }
      return (origin, bytes.takeBytes());
    }

    final (origin, bytes) = switch (_route()) {
      UpdateRoute.github => await from(_Origin.github),
      UpdateRoute.mirror => await from(_Origin.mirror),
      UpdateRoute.auto => await pickUpdateAnswer(
        [from(_Origin.github), from(_Origin.mirror)],
        versionOf: (answer) => _newest(answer.$2),
        grace: const Duration(milliseconds: 1500),
      ),
    };
    _origin = origin;
    return bytes;
  }

  static String? _newest(Uint8List feed) {
    try {
      return parseReleases(jsonDecode(utf8.decode(feed, allowMalformed: true))).firstOrNull?.version;
    } on Object {
      return null;
    }
  }

  Stream<Uint8List> _get(Uri url, int limit, {bool feed = false}) async* {
    final request = await _client!.getUrl(url).timeout(_timeout);
    request.headers.set(HttpHeaders.userAgentHeader, 'Sshairy/$appVersion');
    if (feed) request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
    final response = await request.close().timeout(_timeout);
    if (response.statusCode != HttpStatus.ok || response.contentLength > limit) {
      throw const FsError(FsFailure.failed);
    }
    var size = 0;
    await for (final chunk in response.timeout(_timeout)) {
      size += chunk.length;
      if (size > limit) throw const FsError(FsFailure.failed);
      yield chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    }
  }

  @override
  Future<void> close() async => _client?.close(force: true);

  Never _unsupported() => throw const FsError(FsFailure.unsupported);

  @override
  Future<List<FileEntry>> list(String dir) async => _unsupported();
  @override
  Future<void> mkdir(String path) async => _unsupported();
  @override
  Future<void> rename(String from, String to, {void Function()? checkCurrent}) async => _unsupported();
  @override
  Future<void> replace(String from, String to, {void Function()? checkCurrent}) async => _unsupported();
  @override
  Future<void> delete(String path) async => _unsupported();
  @override
  Future<void> rmdir(String path) async => _unsupported();
  @override
  Future<void> chmod(String path, int mode) async => _unsupported();
  @override
  Future<int> create(
    String path,
    Stream<Uint8List> data, {
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) async => _unsupported();
  @override
  Future<int> append(
    String path,
    Stream<Uint8List> data, {
    required int offset,
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) async => _unsupported();
}
