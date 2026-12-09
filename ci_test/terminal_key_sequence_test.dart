import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/app/composition.dart';
import 'package:sshairy/features/connections/api.dart';
import 'package:sshairy/features/terminal/adapters/zmodem_files.dart';
import 'package:sshairy/features/snippets/domain/key_sequence.dart';
import 'package:sshairy/features/terminal/api.dart';
import 'package:sshairy/features/snippets/api.dart';
import 'package:sshairy/features/workspace/api.dart';
import 'package:sshairy/foundation/data_dir.dart';
import 'package:sshairy/foundation/ids.dart';
import 'package:sshairy/l10n/app_localizations.dart';

class _Channel implements ShellChannel {
  final _stdout = StreamController<Uint8List>.broadcast();
  final _done = Completer<void>();
  final writes = <List<int>>[];
  void emit(List<int> bytes) => _stdout.add(Uint8List.fromList(bytes));

  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => _done.future;
  @override
  void write(Uint8List data) => writes.add(List.of(data));
  @override
  void resize(int cols, int rows) {}
  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_stdout.close());
  }
}

class _Files implements ZModemFiles {
  @override
  Future<String?> saveLocation(String suggestedName) async => null;
  @override
  Future<List<ZModemUpload>> pickUploads() async => const [];
}

void main() {
  group('decodeKeySequence', () {
    test(
      'decodes tmux prefixes, return keys and WindTerm-compatible escapes',
      () {
        expect(decodeKeySequence(r'\x02p'), [0x02, 0x70]);
        expect(decodeKeySequence(r'ls\r'), [0x6c, 0x73, 0x0d]);
        expect(decodeKeySequence(r'\n\t\e\\'), [0x0a, 0x09, 0x1b, 0x5c]);
        expect(decodeKeySequence(r'\x03\xFF'), [0x03, 0xff]);
        expect(decodeKeySequence(r'\m-x'), [0x1b, 0x78]);
      },
    );

    test(
      'decodes the remaining control, Unicode and octal escapes to exact bytes',
      () {
        expect(decodeKeySequence(r'\a\b\f\v\0\010\377'), [
          0x07,
          0x08,
          0x0c,
          0x0b,
          0x00,
          0x08,
          0xff,
        ]);
        expect(decodeKeySequence(r'\c-A\c-?'), [0x01, 0x7f]);
        expect(
          decodeKeySequence(r'\u0024\u5DE6\uD83D\uDE80'),
          utf8.encode(r'$左🚀'),
        );
        expect(
          () => decodeKeySequence(r'\uD800'),
          throwsA(isA<KeySequenceFormatException>()),
        );
      },
    );

    test('encodes literal Unicode and real line endings without treating them as commands', () {
      expect(decodeKeySequence('左\r\n右'), utf8.encode('左\r\n右'));
      expect(decodeKeySequence(r'\\n'), [0x5c, 0x6e]);
    });

    test('rejects malformed, incomplete, oversized and empty sequences before sending', () {
      expect(
        () => decodeKeySequence(''),
        throwsA(isA<KeySequenceFormatException>()),
      );
      expect(
        () => decodeKeySequence(r'末尾\'),
        throwsA(isA<KeySequenceFormatException>()),
      );
      expect(
        () => decodeKeySequence(r'\x0G'),
        throwsA(isA<KeySequenceFormatException>()),
      );
      expect(
        () => decodeKeySequence(r'\777'),
        throwsA(isA<KeySequenceFormatException>()),
      );
      expect(
        () => decodeKeySequence(r'\unknown'),
        throwsA(isA<KeySequenceFormatException>()),
      );
      expect(
        () => decodeKeySequence('a' * 65537),
        throwsA(isA<KeySequenceFormatException>()),
      );
    });
  });

  test('raw sequence writes exact bytes once, without paste framing or added return', () async {
    final channel = _Channel();
    final session = TerminalSession.remote(
      const SessionId('quick-bar-sequence'),
      const LinkTerminalTarget(
        peerId: 'peer',
        peerName: 'Peer',
        remoteId: 'remote',
        title: 'Shell',
        targetLabel: 'Shell',
        kind: LinkTerminalKind.mirror,
      ),
      (_, _) async => channel,
    );
    addTearDown(session.dispose);
    final connecting = session.connect();
    for (var i = 0; i < 100 && session.status != SessionStatus.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(session.status, SessionStatus.connected);
    expect(session.sendKeySequence([0x02, 0x6e]), InsertResult.sent);
    expect(channel.writes, [
      [0x02, 0x6e],
    ]);
    expect(session.sendKeySequence([0x6c, 0x73, 0x0d]), InsertResult.sent);
    expect(channel.writes.last, [0x6c, 0x73, 0x0d]);
    channel.close();
    await connecting;
    expect(session.sendKeySequence([0x02, 0x70]), InsertResult.unavailable);
  });

  test(
    'raw sequence is refused once the shell starts a ZMODEM protocol session',
    () async {
      final channel = _Channel();
      final session = TerminalSession.remote(
        const SessionId('quick-bar-zmodem'),
        const LinkTerminalTarget(
          peerId: 'peer',
          peerName: 'Peer',
          remoteId: 'remote-z',
          title: 'Transfer',
          targetLabel: 'Transfer',
          kind: LinkTerminalKind.mirror,
        ),
        (_, _) async => channel,
        zmodemFiles: _Files(),
      );
      addTearDown(session.dispose);
      final connecting = session.connect();
      for (
        var i = 0;
        i < 100 && session.status != SessionStatus.connected;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      channel.emit([0x2a, 0x2a, 0x18, 0x42, 0x30, 0x30]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final writesBeforeAttempt = channel.writes.length;
      expect(session.sendKeySequence([0x02, 0x6e]), InsertResult.unavailable);
      expect(
        channel.writes.length,
        writesBeforeAttempt,
        reason: 'the user macro must not enter the ZMODEM channel',
      );
      channel.close();
      await connecting;
    },
  );

  testWidgets(
    'desktop bar follows connection state and shortcuts only send once from terminal focus',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('quick-bar-workspace-');
      File('${dir.path}/settings.json').writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'importOffered': true,
          'showMonitor': false,
          'showFiles': false,
          'quickBar': {
            'visible': true,
            'items': [
              {
                'snippetId': 'next',
                'sendMode': 'sequence',
                'shortcut': 'Ctrl+Alt+K',
              },
            ],
          },
        }),
      );
      File('${dir.path}/snippets.json').writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'snippets': [
            {
              'id': 'next',
              'label': 'Next window',
              'text': r'\x02n',
              'tags': [],
            },
          ],
        }),
      );
      final container = ProviderContainer(
        overrides: [
          ...appOverrides(),
          dataDirProvider.overrideWithValue(dir.path),
        ],
      );
      final channel = _Channel();
      final opening = Completer<ShellChannel>();
      container
          .read(workspaceProvider.notifier)
          .openRemote(
            const LinkTerminalTarget(
              peerId: 'peer',
              peerName: 'Peer',
              remoteId: 'r1',
              title: 'Shell',
              targetLabel: 'Shell',
              kind: LinkTerminalKind.mirror,
            ),
            (_, _) => opening.future,
          );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        channel.close();
        container.dispose();
        await tester.runAsync(() async {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: WorkspacePage(openPalette: (_) async {}),
          ),
        ),
      );
      await tester.pump();
      final button = find.widgetWithText(TextButton, 'Next window');
      expect(tester.widget<TextButton>(button).onPressed, isNull);
      opening.complete(channel);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<TextButton>(button).onPressed, isNotNull);
      await tester.tap(button);
      await tester.pump();
      expect(channel.writes, [
        [2, 110],
      ]);
      channel.writes.clear();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(channel.writes, [
        [2, 110],
      ]);
      channel.writes.clear();
      await tester.tap(find.byKey(const ValueKey('quick-bar-manage')));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(channel.writes, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      channel.close();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<TextButton>(button).onPressed, isNull);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
