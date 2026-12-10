import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/dialog.dart';
import 'package:sshairy/features/settings/adapters/update_extract.dart';
import 'package:sshairy/features/settings/application/update_download.dart';
import 'package:sshairy/features/settings/application/update_staging.dart';
import 'package:sshairy/features/settings/application/update_store.dart';
import 'package:sshairy/features/settings/application/updates.dart';
import 'package:sshairy/features/settings/presentation/update_check.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/l10n/app_localizations.dart';

List<int> _makeZip(Map<String, List<int>> files, {String? symlinkName}) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
  }
  if (symlinkName != null) {
    final link = ArchiveFile(symlinkName, 0, const <int>[])..symbolicLink = 'target';
    archive.addFile(link);
  }
  return ZipEncoder().encode(archive);
}

class _Source implements ReleaseSource {
  _Source(this.releases);

  final List<ReleaseNote> releases;

  @override
  Future<List<ReleaseNote>> fetch() async => releases;
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 120 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  group('extractUpdateZip', () {
    test('unpacks valid archives and rejects traversal, absolute paths, drive letters and symlinks', () async {
      final root = Directory.systemTemp.createTempSync('sshairy-extract-');
      addTearDown(() => root.deleteSync(recursive: true));

      final goodZip = File('${root.path}${Platform.pathSeparator}good.zip')
        ..writeAsBytesSync(
          _makeZip({
            'sshairy.exe': 'exe-bytes'.codeUnits,
            'data/flutter_assets/note.txt': 'hello'.codeUnits,
          }),
        );
      final target = '${root.path}${Platform.pathSeparator}out';
      await extractUpdateZip(goodZip.path, target);
      expect(File('$target${Platform.pathSeparator}sshairy.exe').readAsStringSync(), 'exe-bytes');
      expect(
        File('$target${Platform.pathSeparator}data${Platform.pathSeparator}flutter_assets${Platform.pathSeparator}note.txt')
            .readAsStringSync(),
        'hello',
      );

      for (final bad in ['../escape.txt', '/abs.txt', 'C:/drive.txt', 'a/../b.txt']) {
        expect(safeEntryPath(bad), isNull, reason: bad);
        final badZip = File('${root.path}${Platform.pathSeparator}bad.zip')
          ..writeAsBytesSync(_makeZip({bad: [1, 2, 3]}));
        final badOut = '${root.path}${Platform.pathSeparator}bad-out';
        await expectLater(extractUpdateZip(badZip.path, badOut), throwsA(isA<UpdateExtractFailure>()));
        expect(Directory(badOut).existsSync(), isFalse);
      }

      final symZip = File('${root.path}${Platform.pathSeparator}sym.zip')
        ..writeAsBytesSync(_makeZip({'sshairy.exe': [1]}, symlinkName: 'link'));
      final symOut = '${root.path}${Platform.pathSeparator}sym-out';
      await expectLater(extractUpdateZip(symZip.path, symOut), throwsA(isA<UpdateExtractFailure>()));
      expect(Directory(symOut).existsSync(), isFalse);
    });

    test('enforces entry count and total byte limits and cleans up on failure', () async {
      final root = Directory.systemTemp.createTempSync('sshairy-limits-');
      addTearDown(() => root.deleteSync(recursive: true));

      final zip = File('${root.path}${Platform.pathSeparator}many.zip')
        ..writeAsBytesSync(_makeZip({'a.txt': List.filled(16, 1), 'b.txt': List.filled(16, 2), 'c.txt': List.filled(16, 3)}));

      final outEntries = '${root.path}${Platform.pathSeparator}out-entries';
      await expectLater(extractUpdateZip(zip.path, outEntries, maxEntries: 2), throwsA(isA<UpdateExtractFailure>()));
      expect(Directory(outEntries).existsSync(), isFalse);

      final outBytes = '${root.path}${Platform.pathSeparator}out-bytes';
      await expectLater(extractUpdateZip(zip.path, outBytes, maxBytes: 20), throwsA(isA<UpdateExtractFailure>()));
      expect(Directory(outBytes).existsSync(), isFalse);
    });
  });

  group('UpdateStore', () {
    test('verifies package SHA-256 across restarts and drops tampered or missing files', () async {
      final root = Directory.systemTemp.createTempSync('sshairy-store-');
      addTearDown(() => root.deleteSync(recursive: true));

      final downloads = Directory('${root.path}${Platform.pathSeparator}downloads')..createSync();
      final pkg = File('${downloads.path}${Platform.pathSeparator}sshairy-9.9.9-setup.exe')
        ..writeAsBytesSync([1, 2, 3, 4, 5, 6]);
      final digest = sha256.convert([1, 2, 3, 4, 5, 6]).toString();

      final storeA = UpdateStore(() async => Directory('${root.path}${Platform.pathSeparator}updates'));
      await storeA.write(UpdateRecord(version: '9.9.9', path: pkg.path, size: 6, sha256: digest));

      // Fresh store simulates a new process after restart.
      final storeB = UpdateStore(() async => Directory('${root.path}${Platform.pathSeparator}updates'));
      final valid = await storeB.valid('9.9.9');
      expect(valid, isNotNull);
      expect(valid!.path, pkg.path);
      expect(valid.sha256, digest);

      // Tampering with the same length invalidates the record and leaves the user file alone.
      pkg.writeAsBytesSync([1, 2, 3, 4, 5, 9]);
      expect(await storeB.valid('9.9.9'), isNull);
      expect(await storeB.read(), isNull);
      expect(pkg.existsSync(), isTrue);
    });

    test('validates staged directory marker and exe, tracks apply-failed and prunes old leftovers', () async {
      final root = Directory.systemTemp.createTempSync('sshairy-store-staged-');
      addTearDown(() => root.deleteSync(recursive: true));
      final updates = Directory('${root.path}${Platform.pathSeparator}updates')..createSync();
      final store = UpdateStore(() async => updates);

      final staged = Directory('${updates.path}${Platform.pathSeparator}9.9.9')..createSync();
      File('${staged.path}${Platform.pathSeparator}sshairy.exe').writeAsStringSync('bin');
      File('${staged.path}${Platform.pathSeparator}$stagedMarkerName').writeAsStringSync('9.9.9');
      await store.write(UpdateRecord(version: '9.9.9', path: staged.path, size: 100, sha256: 'abc', staged: true));

      final orphan = Directory('${updates.path}${Platform.pathSeparator}orphan')..createSync();
      await store.prune((v) => isNewerVersion(v, '0.1.0'));
      expect(await store.valid('9.9.9'), isNotNull);
      expect(orphan.existsSync(), isFalse);

      // Deleting sshairy.exe invalidates the staged record and sweeps the directory.
      File('${staged.path}${Platform.pathSeparator}sshairy.exe').deleteSync();
      expect(await store.valid('9.9.9'), isNull);
      expect(staged.existsSync(), isFalse);

      // apply-failed matches version and is pruned once current catches up.
      final failed = File('${updates.path}${Platform.pathSeparator}apply-failed.txt')..writeAsStringSync('9.9.9\n');
      expect(await store.applyFailed('9.9.9'), isTrue);
      expect(await store.applyFailed('9.9.10'), isFalse);
      await store.prune((v) => isNewerVersion(v, '9.9.9'));
      expect(failed.existsSync(), isFalse);
    });
  });

  group('UpdateDelivery zip selection', () {
    ReleaseAsset asset(String name) => ReleaseAsset(name: name, url: 'https://example.com/$name', size: 1);

    test('picks architecture zip only for Windows installed or portable builds and never confuses macOS', () {
      final assets = [
        asset('sshairy-1.0.0-windows-x64.zip'),
        asset('sshairy-1.0.0-windows-arm64.zip'),
        asset('sshairy-1.0.0-macos-universal.zip'),
      ];
      expect(
        const UpdateDelivery(operatingSystem: 'windows', installed: true).inPlaceAssetFor(assets)?.name,
        'sshairy-1.0.0-windows-x64.zip',
      );
      expect(
        const UpdateDelivery(
          operatingSystem: 'windows',
          portableWindows: true,
          windowsArm64: true,
        ).inPlaceAssetFor(assets)?.name,
        'sshairy-1.0.0-windows-arm64.zip',
      );
      expect(
        const UpdateDelivery(
          operatingSystem: 'windows',
          installed: true,
          windowsArm64: true,
        ).inPlaceAssetFor([asset('sshairy-1.0.0-windows-x64.zip')])?.name,
        'sshairy-1.0.0-windows-x64.zip',
      );
      expect(const UpdateDelivery(operatingSystem: 'windows').inPlaceAssetFor(assets), isNull);
      expect(const UpdateDelivery(operatingSystem: 'macos').inPlaceAssetFor(assets), isNull);
      expect(
        selectUpdateAsset(assets, operatingSystem: 'macos')?.name,
        'sshairy-1.0.0-macos-universal.zip',
      );
    });
  });

  group('UpdateStaging & StartupUpdatePrompt', () {
    testWidgets('autoUpdate stages zip silently and survives restart; apply-failed falls back to installer', (
      tester,
    ) async {
      HttpOverrides.global = null;
      final zipBytes = _makeZip({'sshairy.exe': 'new-exe'.codeUnits, 'app.dll': 'dll'.codeUnits});
      const zipName = 'sshairy-9.9.9-windows-x64.zip';
      const setupName = 'sshairy-9.9.9-windows-x64-setup.exe';
      final sums = '${sha256.convert(zipBytes)}  $zipName\n';
      var zipFetches = 0;
      final server = (await tester.runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path.endsWith('SHA256SUMS')) {
          response.write(sums);
        } else {
          zipFetches++;
          response.contentLength = zipBytes.length;
          response.add(zipBytes);
        }
        await response.close();
      });

      final temp = (await tester.runAsync(() => Directory.systemTemp.createTemp('sshairy-stage-')))!;
      final updatesDir = Directory('${temp.path}${Platform.pathSeparator}updates');
      final dataDir = Directory('${temp.path}${Platform.pathSeparator}data')..createSync();
      final release = ReleaseNote(
        version: '9.9.9',
        title: 'Sshairy 9.9.9',
        notes: 'In-app update',
        url: 'https://example.com/9.9.9',
        assets: [
          ReleaseAsset(name: zipName, url: 'http://127.0.0.1:${server.port}/$zipName', size: zipBytes.length),
          ReleaseAsset(name: setupName, url: 'http://127.0.0.1:${server.port}/$setupName', size: 10),
          ReleaseAsset(name: 'SHA256SUMS', url: 'http://127.0.0.1:${server.port}/SHA256SUMS', size: sums.length),
        ],
      );
      const delivery = UpdateDelivery(operatingSystem: 'windows', installed: true);

      try {
        final containerA = ProviderContainer(
          overrides: [
            dataDirProvider.overrideWithValue(dataDir.path),
            releaseSourceProvider.overrideWithValue(_Source([release])),
            updateStoreProvider.overrideWithValue(UpdateStore(() async => updatesDir)),
            updateDeliveryProvider.overrideWith((_) async => delivery),
            updateDownloaderProvider.overrideWithValue(() => UpdateDownloader(trustedUrl: (_) => true)),
          ],
        );
        addTearDown(containerA.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: containerA,
            child: const MaterialApp(
              locale: Locale('en'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: StartupUpdatePrompt(child: Scaffold(body: UpdateAvailableButton())),
            ),
          ),
        );
        await _pumpUntil(tester, () => containerA.read(updateStagingProvider).readyFor('9.9.9'));
        expect(zipFetches, 1);
        expect(find.byType(AppDialog), findsNothing, reason: 'autoUpdate stages silently without a popup');

        // Opening the dialog shows Restart and update right away.
        await tester.tap(find.byIcon(Icons.system_update_alt));
        await tester.pumpAndSettle();
        expect(find.text('Restart and update'), findsOneWidget);
        expect(find.text('Later'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());

        // Simulate a fresh restart: restore() reuses the staged directory with zero extra downloads.
        final containerB = ProviderContainer(
          overrides: [
            dataDirProvider.overrideWithValue(dataDir.path),
            releaseSourceProvider.overrideWithValue(_Source([release])),
            updateStoreProvider.overrideWithValue(UpdateStore(() async => updatesDir)),
            updateDeliveryProvider.overrideWith((_) async => delivery),
            updateDownloaderProvider.overrideWithValue(() => UpdateDownloader(trustedUrl: (_) => true)),
          ],
        );
        addTearDown(containerB.dispose);
        await tester.runAsync(() => containerB.read(updateStagingProvider.notifier).restore());
        expect(containerB.read(updateStagingProvider).readyFor('9.9.9'), isTrue);
        expect(zipFetches, 1);

        // If applying 9.9.9 failed, restore() discards staging and the dialog falls back to downloading the installer.
        await tester.runAsync(() async {
          File('${updatesDir.path}${Platform.pathSeparator}apply-failed.txt').writeAsStringSync('9.9.9');
        });
        final containerC = ProviderContainer(
          overrides: [
            dataDirProvider.overrideWithValue(dataDir.path),
            releaseSourceProvider.overrideWithValue(_Source([release])),
            updateStoreProvider.overrideWithValue(UpdateStore(() async => updatesDir)),
            updateDeliveryProvider.overrideWith((_) async => delivery),
            updateDownloaderProvider.overrideWithValue(() => UpdateDownloader(trustedUrl: (_) => true)),
          ],
        );
        addTearDown(containerC.dispose);
        await tester.runAsync(() => containerC.read(updateStagingProvider.notifier).restore());
        expect(containerC.read(updateStagingProvider).readyFor('9.9.9'), isFalse);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: containerC,
            child: const MaterialApp(
              locale: Locale('en'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: StartupUpdatePrompt(child: Scaffold()),
            ),
          ),
        );
        await _pumpUntil(tester, () => find.byType(AppDialog).evaluate().isNotEmpty);
        // Because applyFailed('9.9.9') is true, autoStage refuses the zip and opens the dialog to download setup.exe.
        expect(find.text('Download update'), findsOneWidget);
        expect(zipFetches, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        containerA.dispose();
        containerB.dispose();
        containerC.dispose();
      } finally {
        await tester.runAsync(() async {
          await server.close(force: true);
          for (var i = 0; i < 10 && temp.existsSync(); i++) {
            try {
              temp.deleteSync(recursive: true);
            } on FileSystemException {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
      }
    });
  });
}
