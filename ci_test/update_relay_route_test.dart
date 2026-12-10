import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/adapters/github_update_files.dart';
import 'package:sshairy/features/settings/application/updates.dart';
import 'package:sshairy/features/settings/settings.dart';
import 'package:sshairy/foundation/cancellation.dart';

/// Sends every request to a local server as `/<host><path>` and remembers the real address.
class _Client implements HttpClient {
  _Client(this.port, this.requests);

  final int port;
  final List<Uri> requests;
  final _client = HttpClient();

  @override
  set connectionTimeout(Duration? value) => _client.connectionTimeout = value;

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    requests.add(url);
    return _client.getUrl(Uri.http('127.0.0.1:$port', '/${url.host}${url.path}'));
  }

  @override
  void close({bool force = false}) => _client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _feed(String version, String base) => jsonEncode([
  {
    'tag_name': 'v$version',
    'name': 'v$version',
    'body': '',
    'html_url': 'https://example.test/$version',
    'assets': [
      {'name': 'SHA256SUMS', 'size': 1, 'browser_download_url': '$base/SHA256SUMS'},
    ],
  },
]);

void main() {
  late HttpServer server;
  late List<Uri> requests;
  late Duration githubDelay;
  late bool githubDown;
  late String githubVersion, mirrorVersion;

  setUp(() async {
    requests = [];
    githubDelay = Duration.zero;
    githubDown = false;
    githubVersion = mirrorVersion = '9.0.0';
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      final github = request.uri.path.startsWith('/api.github.com') || request.uri.path.startsWith('/github.com');
      if (github) await Future<void>.delayed(githubDelay);
      if (github && githubDown) {
        request.response.statusCode = 500;
      } else if (request.uri.path.endsWith('releases.json') || request.uri.path.endsWith('/releases')) {
        request.response.write(_feed(github ? githubVersion : mirrorVersion, 'https://x.test'));
      } else {
        request.response.write('package');
      }
      await request.response.close();
    });
  });

  tearDown(() => server.close(force: true));

  GithubUpdateFiles open(UpdateRoute route) =>
      GithubUpdateFiles(CancellationToken(), clientFactory: () => _Client(server.port, requests), route: () => route);

  Future<String> read(GithubUpdateFiles files, String path) async =>
      utf8.decode([for (final chunk in await files.read(path).toList()) ...chunk]);

  test('the mirror route reads the list and the packages from the mirror', () async {
    final files = open(UpdateRoute.mirror);
    await read(files, '/releases.json');
    await read(files, '/9.0.0/SHA256SUMS');
    expect(requests, [Uri.parse(mirrorFeedUrl), Uri.parse(mirrorAssetUrl('9.0.0', 'SHA256SUMS'))]);
  });

  test('the GitHub route never touches the mirror', () async {
    final files = open(UpdateRoute.github);
    await read(files, '/releases.json');
    await read(files, '/9.0.0/SHA256SUMS');
    expect(requests.map((url) => url.host), everyElement(isIn(['api.github.com', 'github.com'])));
  });

  test('auto follows the mirror when GitHub is down', () async {
    githubDown = true;
    final files = open(UpdateRoute.auto);
    await read(files, '/releases.json');
    requests.clear();
    await read(files, '/9.0.0/SHA256SUMS');
    expect(requests.single, Uri.parse(mirrorAssetUrl('9.0.0', 'SHA256SUMS')));
  });

  test('auto takes the quicker origin for the same version and the newer one otherwise', () async {
    githubDelay = const Duration(milliseconds: 300);
    var files = open(UpdateRoute.auto);
    await read(files, '/releases.json');
    requests.clear();
    await read(files, '/9.0.0/SHA256SUMS');
    expect(requests.single.host, Uri.parse(mirrorSite).host, reason: 'the mirror answered first');

    githubVersion = '9.0.1';
    files = open(UpdateRoute.auto);
    await read(files, '/releases.json');
    requests.clear();
    await read(files, '/9.0.1/SHA256SUMS');
    expect(requests.single.host, 'github.com', reason: 'the slower origin has the newer release');
  });
}
