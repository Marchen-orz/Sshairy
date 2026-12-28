import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:sshairy/design/floating_window.dart';
import 'package:sshairy/design/theme.dart' show AppIcons;
import 'package:sshairy/features/files/adapters/large_text_editor.dart';
import 'package:sshairy/features/files/adapters/local_fs.dart';
import 'package:sshairy/features/files/adapters/markdown_preview.dart';
import 'package:sshairy/features/files/application/edits.dart';
import 'package:sshairy/features/files/application/file_ops.dart';
import 'package:sshairy/features/files/application/file_preview.dart';
import 'package:sshairy/features/files/application/open_with.dart';
import 'package:sshairy/features/files/application/text_editor.dart';
import 'package:sshairy/features/files/application/transfers.dart';
import 'package:sshairy/features/files/domain/ansi_text.dart';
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

/// The one-pixel image with a header that claims [width] × [height].
Uint8List _pngOf(int width, int height) {
  final png = Uint8List.fromList(_onePixelPng), data = ByteData.sublistView(png);
  data
    ..setUint32(16, width)
    ..setUint32(20, height)
    ..setUint32(29, getCrc32(Uint8List.sublistView(png, 12, 29)));
  return png;
}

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

  test('readImagePreviewBytes rejects a small file that decodes to too many pixels', () async {
    final fs = _MemoryFs({'/fits.png': _pngOf(8000, 8000), '/bomb.png': _pngOf(8001, 8000)});
    expect(await readImagePreviewBytes(fs, '/fits.png'), hasLength(_onePixelPng.length));
    await expectLater(
      readImagePreviewBytes(fs, '/bomb.png'),
      throwsA(isA<OpFailure>().having((e) => e.code, 'code', 'imageTooManyPixels')),
    );
  });

  test('parseAnsi keeps the text and its styles and drops every other code', () {
    AnsiStyle style({int? fg, int? bg, bool bold = false, bool underline = false}) => (
      fg: fg,
      bg: bg,
      bold: bold,
      dim: false,
      italic: false,
      underline: underline,
      inverse: false,
    );
    expect(parseAnsi('a\x1b[1;31mb\x1b[0mc\x1b[md'), [
      ('a', plainAnsi),
      ('b', style(fg: 1, bold: true)),
      ('cd', plainAnsi),
    ]);
    expect(parseAnsi('\x1b[38;5;196ma\x1b[48;2;1;2;3mb\x1b[39;49;4;94mc'), [
      ('a', style(fg: 0x1ff0000)),
      ('b', style(fg: 0x1ff0000, bg: 0x1010203)),
      ('c', style(fg: 12, underline: true)),
    ]);
    expect(parseAnsi('\x1b]0;title\x07x\x1b[2K\x1b[?25l\x1b(By\x08\x07\n\x1b]8;;http://a\x1b\\z\x1b[38;5m\x1b'), [
      ('xy\nz', plainAnsi),
    ]);
  });

  test('text with terminal codes is told apart from text and binary', () async {
    final dir = Directory.systemTemp.createTempSync('sshairy-ansi-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Future<String> open(List<int> bytes) async {
      final file = File('${dir.path}/f')..writeAsBytesSync(bytes);
      try {
        return (await TextFileDocument.open(LocalFileSystem(), file.path)).text;
      } on OpFailure catch (error) {
        return error.code;
      }
    }

    expect(await open(utf8.encode('ok')), 'ok');
    expect(await open(utf8.encode('\x1b[32mok\x1b[0m')), 'ansiText');
    expect(await open([27, 0, 65]), 'notUtf8Text');
    expect(await open([27, 0xc4, 0xe3]), 'notUtf8Text');
    final fs = _MemoryFs({'/a.log': Uint8List.fromList(utf8.encode('\x1b[32mok\x1b[0m'))});
    expect((await readTextPreviewSlice(fs, '/a.log')).text, '\x1b[32mok\x1b[0m');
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
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('Hello Markdown'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus, isTrue);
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
            source: true,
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

  testWidgets('Markdown opens as source when asked to, empty or too large to render', (tester) async {
    for (final (text, source, rendered) in [
      ('# Title', false, true),
      ('# Title', true, false),
      (' \n', false, false),
      ('a\n' * (maxMarkdownPreviewBytes ~/ 2 + 1), false, false),
    ]) {
      await tester.pumpWidget(
        _hostApp(
          (context) => TextButton(
            onPressed: () =>
                showTextEditor(context, name: 'a.md', text: text, save: (_) async => null, source: source),
            child: const Text('open'),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownPreview), rendered ? findsOneWidget : findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  group('a long document', () {
    final windows = TargetPlatformVariant.only(TargetPlatform.windows);
    final source = List.generate(20000, (i) => 'line $i of the file').join('\n');
    final saved = <String>[];

    Future<LargeTextController> open(WidgetTester tester, String text, {String name = 'a.txt'}) async {
      saved.clear();
      await tester.pumpWidget(
        _hostApp(
          (context) => TextButton(
            onPressed: () => showTextEditor(
              context,
              name: name,
              text: text,
              save: (text) async {
                saved.add(text);
                return null;
              },
            ),
            child: const Text('open'),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return tester.widget<LargeTextEditor>(find.byType(LargeTextEditor)).controller;
    }

    Future<void> ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    /// Replaces [from]..[to] of the caret's line the way an input method does; [composing] while still choosing.
    Future<void> type(WidgetTester tester, String line, int from, int to, String text, {bool composing = false}) async {
      final end = from + text.length;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.textInput.name,
        SystemChannels.textInput.codec.encodeMethodCall(
          MethodCall('TextInputClient.updateEditingStateWithDeltas', [
            -1,
            {
              'deltas': [
                {
                  'oldText': line,
                  'deltaText': text,
                  'deltaStart': from,
                  'deltaEnd': to,
                  'selectionBase': end,
                  'selectionExtent': end,
                  'composingBase': composing ? from : -1,
                  'composingExtent': composing ? end : -1,
                },
              ],
            },
          ]),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    testWidgets('is edited, saved and undone by line', (tester) async {
      final text = await open(tester, source);
      final dirty = find.byIcon(AppIcons.circle);
      expect(text.text == source, isTrue);
      expect(dirty, findsNothing);

      const line = 'line 0 of the file';
      await type(tester, line, 0, 0, 'ni', composing: true);
      await type(tester, 'ni$line', 0, 2, 'ni hao', composing: true);
      await type(tester, 'ni hao$line', 0, 6, '你好');
      expect(text.text == '你好$source', isTrue);
      expect(find.text('Ln 1, Col 3'), findsOneWidget);
      expect(dirty, findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(text.text == '你好    $source', isTrue);
      await ctrl(tester, LogicalKeyboardKey.keyS);
      expect(saved.single == '你好    $source', isTrue);
      expect(dirty, findsNothing);

      await ctrl(tester, LogicalKeyboardKey.keyZ);
      expect(dirty, findsOneWidget);
      await ctrl(tester, LogicalKeyboardKey.keyZ);
      expect(text.text == source, isTrue);
      expect(dirty, findsOneWidget);
    }, variant: windows);

    testWidgets('finds and replaces, each as one undo step', (tester) async {
      final text = await open(tester, source);
      await ctrl(tester, LogicalKeyboardKey.keyH);
      final fields = find.byType(TextField);
      await tester.enterText(fields.first, 'line 15000 ');
      await tester.pumpAndSettle();
      expect(text.selectedText, 'line 15000 ');
      expect(text.position.$1, 15001);
      expect(tester.widget<LargeTextEditor>(find.byType(LargeTextEditor)).scroll.offset, greaterThan(100000));

      await tester.enterText(fields.last, 'row ');
      await tester.tap(find.byTooltip('Replace'));
      await tester.pumpAndSettle();
      final once = source.replaceFirst('line 15000 ', 'row ');
      expect(text.text == once, isTrue);

      await tester.enterText(fields.first, 'line ');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Replace all'));
      await tester.pumpAndSettle();
      expect(text.text == once.replaceAll('line ', 'row '), isTrue);
      await ctrl(tester, LogicalKeyboardKey.keyZ);
      expect(text.text == once, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
    }, variant: windows);

    testWidgets('returns from the Markdown preview where it was', (tester) async {
      await open(tester, source, name: 'a.md');
      final editor = tester.widget<LargeTextEditor>(find.byType(LargeTextEditor));
      editor.scroll.jumpTo(1480);
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('text-editor-md-toggle'));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(editor.focusNode.hasFocus, isTrue);
      expect(editor.scroll.offset, 1480);
    }, variant: windows);

    test('stays in the text field when it is short, mixes line endings or is on a phone', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      expect(LargeTextController.handles(source), isTrue);
      expect(LargeTextController.handles('short'), isFalse);
      expect(LargeTextController.handles('a\r\n$source'), isFalse);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(LargeTextController.handles(source), isFalse);
    });
  });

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
      file('bomb.png', _pngOf(20000, 20000)),
      file('color.log', utf8.encode('\x1b[31mred\x1b[0m plain')),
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
    await doubleClick('bomb.png');
    expect(launcher.launched, ['system broken.png', 'system gbk.txt', 'system bomb.png']);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byKey(const ValueKey('image-preview-window')), findsNothing);

    await doubleClick('ok.png');
    expect(find.byKey(const ValueKey('image-preview-window')), findsOneWidget);
    for (final (name, text) in [('app.js', 'let a = 1;'), ('run.bat', 'echo hi'), ('color.log', null)]) {
      final row = find.descendant(of: find.byType(TransfersPanel), matching: find.text(name));
      final target = find.ancestor(of: row, matching: find.byType(GestureDetector)).first;
      await tester.runAsync(() async {
        tester.widget<GestureDetector>(target).onDoubleTap!();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      if (text == null) continue;
      expect(tester.widgetList<TextField>(find.byType(TextField)).map((f) => f.controller!.text), contains(text));
    }
    final log = tester.widgetList<SelectableText>(find.byType(SelectableText)).map((t) => t.textSpan).nonNulls.single;
    expect(log.toPlainText(), 'red plain');
    expect(find.byKey(const ValueKey('large-preview-head')), findsNothing);
    expect(launcher.launched, hasLength(3));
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
