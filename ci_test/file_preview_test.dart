import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:sshairy/design/floating_window.dart';
import 'package:sshairy/features/files/adapters/markdown_preview.dart';
import 'package:sshairy/features/files/application/edits.dart';
import 'package:sshairy/features/files/application/file_ops.dart';
import 'package:sshairy/features/files/application/file_preview.dart';
import 'package:sshairy/features/files/application/open_with.dart';
import 'package:sshairy/features/files/application/transfers.dart';
import 'package:sshairy/features/files/domain/open_with.dart';
import 'package:sshairy/features/files/domain/transfer.dart';
import 'package:sshairy/features/files/presentation/file_preview.dart';
import 'package:sshairy/features/files/presentation/file_text.dart';
import 'package:sshairy/features/files/presentation/text_editor.dart';
import 'package:sshairy/features/files/presentation/transfers_panel.dart';
import 'package:sshairy/foundation/cancellation.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/file_system.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _MemoryFs implements FileSystem {
  _MemoryFs(this.files);

  final Map<String, Uint8List> files;

  @override
  PathStyle get style => PathStyle.posix;

  @override
  bool get canChmod => false;

  @override
  bool get canReplace => false;

  @override
  Future<String> home() async => '/';

  @override
  Future<String> resolve(String path) async => path;

  @override
  Future<List<FileEntry>> list(String dir) async => const [];

  @override
  Future<FileEntry?> stat(String path) async {
    final data = files[path];
    if (data == null) return null;
    return FileEntry(style.name(path), FileKind.file, size: data.length);
  }

  @override
  Stream<Uint8List> read(String path, {int offset = 0}) async* {
    final data = files[path];
    if (data == null) throw const FsError(FsFailure.notFound);
    if (offset >= data.length) return;
    const chunkSize = 7;
    for (var i = offset; i < data.length; i += chunkSize) {
      final end = (i + chunkSize).clamp(0, data.length);
      yield Uint8List.sublistView(data, i, end);
    }
  }

  @override
  Future<void> mkdir(String path) => throw UnimplementedError();

  @override
  Future<void> rename(String from, String to, {void Function()? checkCurrent}) => throw UnimplementedError();

  @override
  Future<void> replace(String from, String to, {void Function()? checkCurrent}) => throw UnimplementedError();

  @override
  Future<void> delete(String path) => throw UnimplementedError();

  @override
  Future<void> rmdir(String path) => throw UnimplementedError();

  @override
  Future<void> chmod(String path, int mode) => throw UnimplementedError();

  @override
  Future<int> create(
    String path,
    Stream<Uint8List> data, {
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => throw UnimplementedError();

  @override
  Future<int> append(
    String path,
    Stream<Uint8List> data, {
    required int offset,
    void Function(int written)? onProgress,
    CancellationToken? cancel,
    void Function()? checkCurrent,
  }) => throw UnimplementedError();

  @override
  Future<void> close() async {}
}

class _Edits extends ExternalEdits {
  _Edits(this.localPath, this.launched);

  final String localPath;
  final List<String> launched;

  @override
  List<ExternalEdit> build() => [
    ExternalEdit(
      id: 'e',
      host: const HostId('h'),
      hostLabel: 'H',
      remotePath: '/w/p.png',
      localPath: localPath,
      baseline: const FileEntry('p.png', FileKind.file),
    ),
  ];

  @override
  Future<bool> reopen(String id, {OpenWithApp? app}) async {
    launched.add(id);
    return true;
  }
}

class _Downloads extends TransferManager {
  _Downloads(this.paths);

  final List<String> paths;

  @override
  List<Transfer> build() => [
    for (final path in paths)
      Transfer(
        id: TransferId(path),
        batch: 'b',
        source: FileEnd(const HostId('h'), '/w/${localName(path)}', label: 'H'),
        target: FileEnd(null, path),
        created: DateTime(2026),
        state: TransferState.completed,
      ),
  ];
}

String localName(String path) => path.split(RegExp(r'[\\/]')).last;

class _Launcher implements EditorLauncher {
  final launched = <String>[];

  @override
  bool get canChoose => false;

  @override
  Future<List<OpenWithApp>> apps(String fileName) async => const [];

  @override
  Future<OpenWithApp?> program(String executable) async => null;

  @override
  Future<EditorLaunch> launch(OpenWithApp app, String path) async {
    launched.add('${app.id} ${localName(path)}');
    return const EditorLaunch.started();
  }
}

final _onePixelPng = Uint8List.fromList(
  base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='),
);

Widget _hostApp(Widget Function(BuildContext context) builder) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(
    body: FloatingWindowHost(
      child: Builder(builder: builder),
    ),
  ),
);

void main() {
  test('isMarkdownFile and isPreviewableImageFile recognize supported extensions', () {
    expect(isMarkdownFile('README.md'), isTrue);
    expect(isMarkdownFile('notes.MARKDOWN'), isTrue);
    expect(isMarkdownFile('notes.txt'), isFalse);

    expect(isPreviewableImageFile('a.png'), isTrue);
    expect(isPreviewableImageFile('photo.JPEG'), isTrue);
    expect(isPreviewableImageFile('icon.webp'), isTrue);
    expect(isPreviewableImageFile('anim.gif'), isTrue);
    expect(isPreviewableImageFile('pic.bmp'), isTrue);
    expect(isPreviewableImageFile('archive.tar.gz'), isFalse);
  });

  test('readTextPreviewSlice handles head, tail UTF-8 boundaries, small files, and binary rejection', () async {
    final chinese = Uint8List.fromList(utf8.encode('头部测试中文内容尾部结束'));
    final fs = _MemoryFs({
      '/big.log': chinese,
      '/small.txt': Uint8List.fromList(utf8.encode('hello\r\nworld')),
      '/bin.dat': Uint8List.fromList([0x61, 0x00, 0x62]),
    });

    final head = await readTextPreviewSlice(fs, '/big.log', slice: TextPreviewSlice.head, maxBytes: 10);
    expect(head.truncated, isTrue);
    expect(head.slice, TextPreviewSlice.head);
    expect(head.totalBytes, chinese.length);
    expect(head.text, '头部测');

    final tail = await readTextPreviewSlice(fs, '/big.log', slice: TextPreviewSlice.tail, maxBytes: 10);
    expect(tail.truncated, isTrue);
    expect(tail.slice, TextPreviewSlice.tail);
    expect(tail.totalBytes, chinese.length);
    expect(tail.text, '部结束');

    final small = await readTextPreviewSlice(fs, '/small.txt', maxBytes: 64);
    expect(small.truncated, isFalse);
    expect(small.text, 'hello\nworld');

    await expectLater(
      readTextPreviewSlice(fs, '/bin.dat'),
      throwsA(isA<OpFailure>().having((e) => e.code, 'code', 'notUtf8Text')),
    );
  });

  test('EditorApps defaults previewable images to built-in and persists system overrides', () {
    const apps = EditorApps();
    expect(apps.defaultForFile('photo.png'), const OpenWithApp.builtIn());

    final override = apps.withDefault('photo.png', const OpenWithApp.system());
    expect(override.forFile('photo.png'), const OpenWithApp.system());
    expect(override.defaultForFile('photo.png'), const OpenWithApp.system());

    final roundTrip = EditorApps.fromJson(override.toJson().cast<String, dynamic>());
    expect(roundTrip.defaultForFile('photo.png'), const OpenWithApp.system());

    final restored = roundTrip.withDefault('photo.png', const OpenWithApp.builtIn());
    expect(restored.isEmpty, isTrue);
    expect(restored.defaultForFile('photo.png'), const OpenWithApp.builtIn());
  });

  test('long Markdown lists and tables are cut into pieces that keep numbering, rows and links', () {
    final list = List.generate(50, (i) => '${i + 3}. item $i').join('\n');
    final rows = List.generate(45, (i) => '| a$i | b$i |').join('\n');
    final blocks = parseMarkdownBlocks('See [docs][d].\n\n$list\n\n| A | B |\n|---|---|\n$rows\n\n[d]: https://a.example');
    expect(blocks.map((b) => b.tag), ['p', 'ol', 'ol', 'ol', 'table', 'table', 'table']);
    expect((blocks.first.children![1] as md.Element).attributes['href'], 'https://a.example');
    expect(blocks.skip(1).take(3).map((b) => b.attributes['start']), ['3', '23', '43']);
    expect(blocks.skip(4).map((b) => (b.children!.last as md.Element).children!.length), [20, 20, 5]);
    expect((blocks[4].children!.first as md.Element).tag, 'thead');
    expect(blocks[5].children, hasLength(1));
  });

  testWidgets('a long Markdown list or table builds only what is near the viewport', (tester) async {
    for (final text in [
      List.generate(3000, (i) => '${i + 1}. item').join('\n'),
      '| A | B |\n|---|---|\n${List.generate(3000, (i) => '| a$i | b$i |').join('\n')}',
    ]) {
      await tester.pumpWidget(_hostApp((_) => MarkdownPreview(text)));
      await tester.pump();
      expect(find.byType(SelectableText).evaluate().length, inInclusiveRange(10, 300));
    }
    expect(tester.takeException(), isNull);
  });

  test('readImagePreviewBytes loads within cap and rejects oversized or undecodable images', () async {
    final fs = _MemoryFs({'/ok.png': _onePixelPng, '/huge.png': Uint8List(32)});
    expect(await readImagePreviewBytes(fs, '/ok.png', maxBytes: 1024), _onePixelPng);
    await expectLater(
      readImagePreviewBytes(fs, '/huge.png', maxBytes: 16),
      throwsA(isA<OpFailure>().having((e) => e.code, 'code', 'imageTooLarge')),
    );
    await expectLater(
      readImagePreviewBytes(fs, '/huge.png'),
      throwsA(isA<OpFailure>().having((e) => e.code, 'code', 'imageUnsupported')),
    );
  });

  testWidgets('MarkdownPreview rejects oversized documents cleanly', (tester) async {
    final big = 'a' * (maxMarkdownPreviewBytes + 1);
    await tester.pumpWidget(_hostApp((_) => MarkdownPreview(big)));
    await tester.pumpAndSettle();
    expect(find.textContaining('256 KiB'), findsOneWidget);
  });

  testWidgets('text editor toggles rendered Markdown preview for .md files only', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _hostApp(
        (context) => Row(
          children: [
            TextButton(
              onPressed: () => showTextEditor(
                context,
                id: 'md',
                name: 'README.md',
                text: '# Hello Markdown\n\nBody text',
                save: (_) async => null,
              ),
              child: const Text('open md'),
            ),
            TextButton(
              onPressed: () => showTextEditor(
                context,
                id: 'txt',
                name: 'plain.txt',
                text: 'plain body',
                save: (_) async => null,
              ),
              child: const Text('open txt'),
            ),
          ],
        ),
      ),
    );

    await tester.tap(find.text('open md'));
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('text-editor-md-toggle'));
    expect(toggle, findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    final editorStateBefore = tester.state<EditableTextState>(find.byType(EditableText));
    final scrollController = tester.widget<TextField>(find.byType(TextField)).scrollController!;

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(TextField, skipOffstage: false), findsOneWidget);
    expect(find.textContaining('Hello Markdown'), findsOneWidget);
    expect(find.textContaining('Body text'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '# Hello Markdown\n\nBody text');
    expect(identical(tester.state<EditableTextState>(find.byType(EditableText)), editorStateBefore), isTrue);
    expect(identical(tester.widget<TextField>(find.byType(TextField)).scrollController, scrollController), isTrue);

    final closeLabel = AppLocalizations.of(tester.element(toggle)).close;
    await tester.tap(find.byTooltip(closeLabel));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open txt'));
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving the Markdown preview returns focus, undo and scroll position', (tester) async {
    await tester.pumpWidget(
      _hostApp(
        (context) => TextButton(
          onPressed: () => showTextEditor(
            context,
            name: 'a.md',
            text: List.generate(400, (i) => 'line $i').join('\n'),
            save: (_) async => null,
          ),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    final original = field.controller!.text;
    await tester.pump(const Duration(seconds: 1));
    tester.testTextInput.updateEditingValue(
      TextEditingValue(text: 'X$original', selection: const TextSelection.collapsed(offset: 1)),
    );
    await tester.pump(const Duration(seconds: 1));
    field.scrollController!.jumpTo(1480);
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('text-editor-md-toggle'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isTrue);
    expect(field.scrollController!.offset, 1480);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(field.controller!.text, original);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('the transfers panel reopens an image in the preview, or in the system app when too large', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-preview-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/p.png')..writeAsBytesSync(_onePixelPng);
    final launched = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dataDirProvider.overrideWithValue(dir.path),
          editsProvider.overrideWith(() => _Edits(file.path, launched)),
        ],
        child: _hostApp((_) => const TransfersPanel()),
      ),
    );
    final open = find.byTooltip(AppLocalizations.of(tester.element(find.byType(TransfersPanel))).open);
    Future<void> press() async {
      await tester.runAsync(() async {
        await tester.tap(open);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    file.openSync(mode: FileMode.append)
      ..truncateSync(maxImagePreviewBytes + 1)
      ..closeSync();
    await press();
    expect(launched, ['e']);
    expect(find.byKey(const ValueKey('image-preview-window')), findsNothing);

    file.writeAsBytesSync(_onePixelPng);
    await press();
    expect(launched, ['e']);
    expect(find.byKey(const ValueKey('image-preview-window')), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('double-clicking a finished download previews it, and only hands the system what cannot be shown', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sshairy-downloads-');
    addTearDown(() => dir.deleteSync(recursive: true));
    String file(String name, List<int> bytes) => (File('${dir.path}/$name')..writeAsBytesSync(bytes)).path;
    final launcher = _Launcher();
    final paths = [
      file('ok.png', _onePixelPng),
      file('broken.png', utf8.encode('not an image')),
      file('gbk.txt', [0xc4, 0xe3, 0xba, 0xc3]),
      file('run.exe', utf8.encode('MZ')),
      file('app.js', utf8.encode('let a = 1;')),
      file('run.bat', utf8.encode('echo hi')),
    ];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dataDirProvider.overrideWithValue(dir.path),
          editsProvider.overrideWith(() => _Edits('', [])),
          transfersProvider.overrideWith(() => _Downloads(paths)),
          editorLauncherProvider.overrideWithValue(launcher),
        ],
        child: _hostApp((_) => const TransfersPanel()),
      ),
    );
    Future<void> doubleClick(String name) async {
      await tester.tap(find.text(name));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.runAsync(() async {
        await tester.tap(find.text(name));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    await doubleClick('broken.png');
    await doubleClick('gbk.txt');
    await doubleClick('run.exe');
    expect(launcher.launched, ['system broken.png', 'system gbk.txt']);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byKey(const ValueKey('image-preview-window')), findsNothing);

    await doubleClick('ok.png');
    expect(find.byKey(const ValueKey('image-preview-window')), findsOneWidget);
    for (final (name, text) in [('app.js', 'let a = 1;'), ('run.bat', 'echo hi')]) {
      final row = find.descendant(of: find.byType(TransfersPanel), matching: find.text(name));
      final target = find.ancestor(of: row, matching: find.byType(GestureDetector)).first;
      await tester.runAsync(() async {
        tester.widget<GestureDetector>(target).onDoubleTap!();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widgetList<TextField>(find.byType(TextField)).map((f) => f.controller!.text), contains(text));
    }
    expect(launcher.launched, hasLength(2));
  });

  testWidgets('large text preview switches between head and tail slices', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _hostApp(
        (context) => TextButton(
          onPressed: () => showLargeTextPreview(
            context,
            id: 'log',
            name: 'server.log',
            initial: const TextPreviewData(
              text: 'HEAD_LINE',
              totalBytes: 4096,
              shownBytes: 9,
              slice: TextPreviewSlice.head,
              truncated: true,
            ),
            loadSlice: (slice) async => TextPreviewData(
              text: slice == TextPreviewSlice.tail ? 'TAIL_LINE' : 'HEAD_LINE',
              totalBytes: 4096,
              shownBytes: 9,
              slice: slice,
              truncated: true,
            ),
          ),
          child: const Text('open log'),
        ),
      ),
    );

    await tester.tap(find.text('open log'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('large-text-preview-window')), findsOneWidget);
    expect(find.text('HEAD_LINE'), findsOneWidget);
    expect(find.textContaining('Read-only preview'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('large-preview-tail')));
    await tester.pumpAndSettle();
    expect(find.text('TAIL_LINE'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('image preview renders bytes in a floating window', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _hostApp(
        (context) => TextButton(
          onPressed: () => showImagePreview(context, id: 'img', name: 'pixel.png', bytes: _onePixelPng),
          child: const Text('open img'),
        ),
      ),
    );

    await tester.tap(find.text('open img'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('image-preview-window')), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text(formatSize(_onePixelPng.length)), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
