import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/platform/data_location.dart';

/// A portable copy and an installed copy keep separate data folders: neither reads nor writes the
/// other's record, and the portable copy always resolves the folder its launcher names.
void main() {
  late Directory root, system, portable;

  setUp(() {
    root = Directory.systemTemp.createTempSync('sshairy-location-');
    system = Directory('${root.path}${Platform.pathSeparator}system')..createSync(recursive: true);
    portable = Directory('${root.path}${Platform.pathSeparator}portable')..createSync(recursive: true);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  Map<String, String> launcherEnvironment() => {DataLocation.portableEnvironment: portable.path};

  void writeSettings(Directory folder, int revision) {
    folder.createSync(recursive: true);
    File('${folder.path}${Platform.pathSeparator}settings.json').writeAsStringSync(
      jsonEncode({'schemaVersion': 1, 'revision': revision}),
    );
  }

  String bootstrapOf() => '${portable.path}${Platform.pathSeparator}${DataLocation.portableFolder}';

  String pointerOf(String folder) => '$folder${Platform.pathSeparator}${DataLocation.pointerName}';

  Map<String, dynamic>? record(String folder) {
    final file = File(pointerOf(folder));
    if (!file.existsSync()) return null;
    return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }

  test('a portable copy keeps its own folder when the default folder has data', () {
    writeSettings(system, 55);

    final run = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(run.path, bootstrapOf());
    expect(Directory(bootstrapOf()).existsSync(), isTrue, reason: 'the portable folder holds the data');

    // Nothing is written in the default folder, so the installed copy stays where it is.
    expect(File(pointerOf(system.path)).existsSync(), isFalse);
  });

  test('a portable copy ignores the default folder\'s record', () {
    final elsewhere = Directory('${root.path}${Platform.pathSeparator}elsewhere')..createSync(recursive: true);
    writeSettings(elsewhere, 40);
    File(pointerOf(system.path)).writeAsStringSync(
      jsonEncode({'schemaVersion': 1, 'path': elsewhere.path}),
    );

    final run = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(run.path, bootstrapOf());
    expect(record(system.path)?['path'], elsewhere.path, reason: 'the installed copy keeps its own record');
  });

  test('a portable copy mirrors the renderer only when moved elsewhere, without touching system', () {
    final run = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(run.path, bootstrapOf());

    // Data in the default portable folder already has its own settings.json; no pointer is needed.
    mirrorRenderer(run, 'impeller');
    expect(File(pointerOf(bootstrapOf())).existsSync(), isFalse);
    expect(File(pointerOf(system.path)).existsSync(), isFalse);

    final target = '${root.path}${Platform.pathSeparator}elsewhere';
    requestDataMove(run, target, useExisting: false, renderer: 'skia');
    final moved = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    mirrorRenderer(moved, 'impeller');
    expect(record(bootstrapOf())?['renderer'], 'impeller');
    expect(File(pointerOf(system.path)).existsSync(), isFalse);

    // Moving back to the default folder removes the pointer even when a renderer was passed.
    requestDataMove(moved, bootstrapOf(), useExisting: false, renderer: 'impeller');
    final back = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(back.isDefault, isTrue);
    expect(File(pointerOf(bootstrapOf())).existsSync(), isFalse);
  });

  test('a copy started without the launcher keeps its own folder', () {
    writeSettings(Directory(bootstrapOf()), 9);

    final portableRun = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(portableRun.path, bootstrapOf());
    expect(File(pointerOf(system.path)).existsSync(), isFalse, reason: 'a portable copy writes nothing there');

    writeSettings(system, 3);
    final directRun = resolveDataLocation(systemDir: system.path, environment: const {});
    expect(directRun.path, system.path);
    expect(directRun.portableRoot, isNull);
  });

  test('a direct launch keeps its own folder when no record exists', () {
    writeSettings(system, 3);

    final run = resolveDataLocation(systemDir: system.path, environment: const {});
    expect(run.path, system.path);
    expect(run.isDefault, isTrue);
    expect(File(pointerOf(system.path)).existsSync(), isFalse, reason: 'nothing to remember');
  });

  test('a pending move is written back beside the data, not beside the launcher', () {
    final from = Directory('${root.path}${Platform.pathSeparator}old')..createSync();
    File('${from.path}${Platform.pathSeparator}settings.json').writeAsStringSync('{}');
    final to = '${root.path}${Platform.pathSeparator}new';
    final bootstrap = Directory(bootstrapOf())..createSync(recursive: true);
    File(joinPath(bootstrap.path, DataLocation.pointerName)).writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'pending': {'from': from.path, 'to': to, 'mode': 'move'},
      }),
    );

    final run = resolveDataLocation(systemDir: system.path, environment: launcherEnvironment());
    expect(run.path, to);
    expect(File('$to${Platform.pathSeparator}settings.json').existsSync(), isTrue, reason: 'the move ran');

    final written = record(bootstrapOf());
    expect(written?['pending'], isNull, reason: 'the request is replaced by its outcome');
    expect(written?['path'], to);
    expect(
      File(pointerOf(portable.path)).existsSync(),
      isFalse,
      reason: 'the launcher folder holds no record',
    );
  });
}
