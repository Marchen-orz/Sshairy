import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/settings/application/update_download.dart';
import 'package:sshairy/features/settings/application/updates.dart';

void main() {
  late HttpServer server;
  late Directory folder;
  late String sums;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('sshairy-checksum-');
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      if (request.uri.path == '/SHA256SUMS') {
        request.response.write(sums);
      } else if (request.uri.path == '/sshairy-9.9.9-windows-x64.zip') {
        request.response.add(List.filled(64, 7));
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await folder.delete(recursive: true);
  });

  ReleaseNote release(String zip) => ReleaseNote(
    version: '9.9.9',
    title: '',
    notes: '',
    url: '',
    assets: [
      ReleaseAsset(name: 'sshairy-9.9.9-windows-x64.zip', url: 'http://127.0.0.1:${server.port}/$zip', size: 64),
      ReleaseAsset(name: 'SHA256SUMS', url: 'http://127.0.0.1:${server.port}/SHA256SUMS', size: 0),
    ],
  );

  Future<Object> failure(ReleaseNote note) async {
    final downloader = UpdateDownloader(downloadsDirectory: () async => folder, trustedUrl: (_) => true);
    try {
      await downloader.download(note, asset: note.assets.first, onProgress: (_) {});
    } on Object catch (error) {
      return error;
    }
    fail('the download should have failed');
  }

  test('a file that does not match SHA256SUMS fails as a mismatch and is not kept', () async {
    sums = '${'0' * 64}  sshairy-9.9.9-windows-x64.zip\n';
    final error = await failure(release('sshairy-9.9.9-windows-x64.zip'));
    expect(UpdateDownloadState.failed(error).mismatch, isTrue);
    expect(await folder.list().toList(), isEmpty);
  });

  test('a network failure is not reported as a mismatch', () async {
    sums = '';
    final error = await failure(release('missing.zip'));
    expect(error, isA<UpdateDownloadFailure>());
    expect(UpdateDownloadState.failed(error).mismatch, isFalse);
  });
}
