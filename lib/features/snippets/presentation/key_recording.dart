import 'dart:convert';

import 'package:flutter/services.dart';

final _modifierKeys = {
  LogicalKeyboardKey.controlLeft,
  LogicalKeyboardKey.controlRight,
  LogicalKeyboardKey.shiftLeft,
  LogicalKeyboardKey.shiftRight,
  LogicalKeyboardKey.altLeft,
  LogicalKeyboardKey.altRight,
  LogicalKeyboardKey.metaLeft,
  LogicalKeyboardKey.metaRight,
  LogicalKeyboardKey.capsLock,
  LogicalKeyboardKey.numLock,
  LogicalKeyboardKey.fn,
};

/// Final byte of the CSI or SS3 form, and the `~` code where the key uses one.
final _cursorKeys = <LogicalKeyboardKey, String>{
  LogicalKeyboardKey.arrowUp: 'A',
  LogicalKeyboardKey.arrowDown: 'B',
  LogicalKeyboardKey.arrowRight: 'C',
  LogicalKeyboardKey.arrowLeft: 'D',
  LogicalKeyboardKey.home: 'H',
  LogicalKeyboardKey.end: 'F',
  LogicalKeyboardKey.f1: 'P',
  LogicalKeyboardKey.f2: 'Q',
  LogicalKeyboardKey.f3: 'R',
  LogicalKeyboardKey.f4: 'S',
};
final _tildeKeys = <LogicalKeyboardKey, int>{
  LogicalKeyboardKey.insert: 2,
  LogicalKeyboardKey.delete: 3,
  LogicalKeyboardKey.pageUp: 5,
  LogicalKeyboardKey.pageDown: 6,
  LogicalKeyboardKey.f5: 15,
  LogicalKeyboardKey.f6: 17,
  LogicalKeyboardKey.f7: 18,
  LogicalKeyboardKey.f8: 19,
  LogicalKeyboardKey.f9: 20,
  LogicalKeyboardKey.f10: 21,
  LogicalKeyboardKey.f11: 23,
  LogicalKeyboardKey.f12: 24,
};
final _functionKeys = {LogicalKeyboardKey.f1, LogicalKeyboardKey.f2, LogicalKeyboardKey.f3, LogicalKeyboardKey.f4};

/// The bytes an xterm-compatible terminal sends for one key press, or null for keys a sequence cannot hold.
List<int>? recordedKeyBytes(KeyEvent event) {
  if (event is KeyUpEvent || _modifierKeys.contains(event.logicalKey)) return null;
  final keyboard = HardwareKeyboard.instance;
  if (keyboard.isMetaPressed) return null;
  final ctrl = keyboard.isControlPressed, alt = keyboard.isAltPressed, shift = keyboard.isShiftPressed;
  final key = event.logicalKey;
  final modifier = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
  List<int> escape(String body) => [0x1b, ...ascii.encode(body)];

  final cursor = _cursorKeys[key];
  if (cursor != null) {
    if (modifier > 1) return escape('[1;$modifier$cursor');
    return escape('${_functionKeys.contains(key) ? 'O' : '['}$cursor');
  }
  final tilde = _tildeKeys[key];
  if (tilde != null) return escape(modifier > 1 ? '[$tilde;$modifier~' : '[$tilde~');

  final prefix = alt ? const [0x1b] : const <int>[];
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) return [...prefix, 0x0d];
  if (key == LogicalKeyboardKey.escape) return [...prefix, 0x1b];
  if (key == LogicalKeyboardKey.backspace) return [...prefix, ctrl ? 0x08 : 0x7f];
  if (key == LogicalKeyboardKey.tab) return shift ? escape('[Z') : [...prefix, 0x09];

  final id = key.keyId;
  if (ctrl) {
    final int control;
    if (id >= 0x61 && id <= 0x7a) {
      control = id & 0x1f;
    } else if (id >= 0x5b && id <= 0x5f) {
      control = id & 0x1f;
    } else if (id == 0x20 || id == 0x32) {
      control = 0;
    } else {
      return null;
    }
    return [...prefix, control];
  }
  final character = event.character;
  if (character != null && character.isNotEmpty && character.codeUnitAt(0) >= 0x20 && character != '\x7f') {
    return [...prefix, ...utf8.encode(character)];
  }
  if (id >= 0x20 && id <= 0x7e) return [...prefix, shift && id >= 0x61 && id <= 0x7a ? id - 0x20 : id];
  return null;
}
