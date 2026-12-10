import 'package:flutter/services.dart';

/// Shared JS/Win32 virtual key codes expected by QLink's `InputEvent::Key`.
class QlinkKeyCodes {
  static const int backspace = 8;
  static const int tab = 9;
  static const int enter = 13;
  static const int shift = 16;
  static const int ctrl = 17;
  static const int alt = 18;
  static const int capsLock = 20;
  static const int escape = 27;
  static const int space = 32;
  static const int pageUp = 33;
  static const int pageDown = 34;
  static const int end = 35;
  static const int home = 36;
  static const int arrowLeft = 37;
  static const int arrowUp = 38;
  static const int arrowRight = 39;
  static const int arrowDown = 40;
  static const int insert = 45;
  static const int delete = 46;
  static const int metaLeft = 91;
  static const int metaRight = 93;
}

/// Maps a Flutter `PhysicalKeyboardKey` (hardware Bluetooth / OTG / desktop keyboard)
/// to the unified QLink JS/Win32 virtual keycode.
int? physicalKeyToJsKeyCode(PhysicalKeyboardKey key) {
  return _physicalKeyMap[key];
}

/// Converts a single printable ASCII character (or `\n` / `\t`) into a `(keyCode, needsShift)`
/// tuple so sticky modifiers (`Ctrl`/`Alt`/`Cmd`) on soft keyboards trigger real shortcut combos.
({int keyCode, bool needsShift})? asciiCharToKeyCombo(String ch) {
  if (ch.length != 1) return null;
  final code = ch.codeUnitAt(0);
  if (code >= 0x61 && code <= 0x7A) {
    // 'a'..'z' -> 65..90
    return (keyCode: code - 32, needsShift: false);
  }
  if (code >= 0x41 && code <= 0x5A) {
    // 'A'..'Z' -> 65..90 + shift
    return (keyCode: code, needsShift: true);
  }
  if (code >= 0x30 && code <= 0x39) {
    // '0'..'9' -> 48..57
    return (keyCode: code, needsShift: false);
  }
  return switch (ch) {
    ' ' => (keyCode: QlinkKeyCodes.space, needsShift: false),
    '\n' || '\r' => (keyCode: QlinkKeyCodes.enter, needsShift: false),
    '\t' => (keyCode: QlinkKeyCodes.tab, needsShift: false),
    ';' => (keyCode: 186, needsShift: false),
    ':' => (keyCode: 186, needsShift: true),
    '=' => (keyCode: 187, needsShift: false),
    '+' => (keyCode: 187, needsShift: true),
    ',' => (keyCode: 188, needsShift: false),
    '<' => (keyCode: 188, needsShift: true),
    '-' => (keyCode: 189, needsShift: false),
    '_' => (keyCode: 189, needsShift: true),
    '.' => (keyCode: 190, needsShift: false),
    '>' => (keyCode: 190, needsShift: true),
    '/' => (keyCode: 191, needsShift: false),
    '?' => (keyCode: 191, needsShift: true),
    '`' => (keyCode: 192, needsShift: false),
    '~' => (keyCode: 192, needsShift: true),
    '[' => (keyCode: 219, needsShift: false),
    '{' => (keyCode: 219, needsShift: true),
    '\\' => (keyCode: 220, needsShift: false),
    '|' => (keyCode: 220, needsShift: true),
    ']' => (keyCode: 221, needsShift: false),
    '}' => (keyCode: 221, needsShift: true),
    '\'' => (keyCode: 222, needsShift: false),
    '"' => (keyCode: 222, needsShift: true),
    '!' => (keyCode: 49, needsShift: true),
    '@' => (keyCode: 50, needsShift: true),
    '#' => (keyCode: 51, needsShift: true),
    r'$' => (keyCode: 52, needsShift: true),
    '%' => (keyCode: 53, needsShift: true),
    '^' => (keyCode: 54, needsShift: true),
    '&' => (keyCode: 55, needsShift: true),
    '*' => (keyCode: 56, needsShift: true),
    '(' => (keyCode: 57, needsShift: true),
    ')' => (keyCode: 48, needsShift: true),
    _ => null,
  };
}

final Map<PhysicalKeyboardKey, int> _physicalKeyMap = {
  PhysicalKeyboardKey.backspace: QlinkKeyCodes.backspace,
  PhysicalKeyboardKey.tab: QlinkKeyCodes.tab,
  PhysicalKeyboardKey.enter: QlinkKeyCodes.enter,
  PhysicalKeyboardKey.numpadEnter: QlinkKeyCodes.enter,
  PhysicalKeyboardKey.shiftLeft: QlinkKeyCodes.shift,
  PhysicalKeyboardKey.shiftRight: QlinkKeyCodes.shift,
  PhysicalKeyboardKey.controlLeft: QlinkKeyCodes.ctrl,
  PhysicalKeyboardKey.controlRight: QlinkKeyCodes.ctrl,
  PhysicalKeyboardKey.altLeft: QlinkKeyCodes.alt,
  PhysicalKeyboardKey.altRight: QlinkKeyCodes.alt,
  PhysicalKeyboardKey.capsLock: QlinkKeyCodes.capsLock,
  PhysicalKeyboardKey.escape: QlinkKeyCodes.escape,
  PhysicalKeyboardKey.space: QlinkKeyCodes.space,
  PhysicalKeyboardKey.pageUp: QlinkKeyCodes.pageUp,
  PhysicalKeyboardKey.pageDown: QlinkKeyCodes.pageDown,
  PhysicalKeyboardKey.end: QlinkKeyCodes.end,
  PhysicalKeyboardKey.home: QlinkKeyCodes.home,
  PhysicalKeyboardKey.arrowLeft: QlinkKeyCodes.arrowLeft,
  PhysicalKeyboardKey.arrowUp: QlinkKeyCodes.arrowUp,
  PhysicalKeyboardKey.arrowRight: QlinkKeyCodes.arrowRight,
  PhysicalKeyboardKey.arrowDown: QlinkKeyCodes.arrowDown,
  PhysicalKeyboardKey.insert: QlinkKeyCodes.insert,
  PhysicalKeyboardKey.delete: QlinkKeyCodes.delete,
  PhysicalKeyboardKey.metaLeft: QlinkKeyCodes.metaLeft,
  PhysicalKeyboardKey.metaRight: QlinkKeyCodes.metaRight,
  // Digits 0-9
  PhysicalKeyboardKey.digit0: 48,
  PhysicalKeyboardKey.digit1: 49,
  PhysicalKeyboardKey.digit2: 50,
  PhysicalKeyboardKey.digit3: 51,
  PhysicalKeyboardKey.digit4: 52,
  PhysicalKeyboardKey.digit5: 53,
  PhysicalKeyboardKey.digit6: 54,
  PhysicalKeyboardKey.digit7: 55,
  PhysicalKeyboardKey.digit8: 56,
  PhysicalKeyboardKey.digit9: 57,
  // Letters A-Z
  PhysicalKeyboardKey.keyA: 65,
  PhysicalKeyboardKey.keyB: 66,
  PhysicalKeyboardKey.keyC: 67,
  PhysicalKeyboardKey.keyD: 68,
  PhysicalKeyboardKey.keyE: 69,
  PhysicalKeyboardKey.keyF: 70,
  PhysicalKeyboardKey.keyG: 71,
  PhysicalKeyboardKey.keyH: 72,
  PhysicalKeyboardKey.keyI: 73,
  PhysicalKeyboardKey.keyJ: 74,
  PhysicalKeyboardKey.keyK: 75,
  PhysicalKeyboardKey.keyL: 76,
  PhysicalKeyboardKey.keyM: 77,
  PhysicalKeyboardKey.keyN: 78,
  PhysicalKeyboardKey.keyO: 79,
  PhysicalKeyboardKey.keyP: 80,
  PhysicalKeyboardKey.keyQ: 81,
  PhysicalKeyboardKey.keyR: 82,
  PhysicalKeyboardKey.keyS: 83,
  PhysicalKeyboardKey.keyT: 84,
  PhysicalKeyboardKey.keyU: 85,
  PhysicalKeyboardKey.keyV: 86,
  PhysicalKeyboardKey.keyW: 87,
  PhysicalKeyboardKey.keyX: 88,
  PhysicalKeyboardKey.keyY: 89,
  PhysicalKeyboardKey.keyZ: 90,
  // Numpad
  PhysicalKeyboardKey.numpad0: 96,
  PhysicalKeyboardKey.numpad1: 97,
  PhysicalKeyboardKey.numpad2: 98,
  PhysicalKeyboardKey.numpad3: 99,
  PhysicalKeyboardKey.numpad4: 100,
  PhysicalKeyboardKey.numpad5: 101,
  PhysicalKeyboardKey.numpad6: 102,
  PhysicalKeyboardKey.numpad7: 103,
  PhysicalKeyboardKey.numpad8: 104,
  PhysicalKeyboardKey.numpad9: 105,
  PhysicalKeyboardKey.numpadMultiply: 106,
  PhysicalKeyboardKey.numpadAdd: 107,
  PhysicalKeyboardKey.numpadSubtract: 109,
  PhysicalKeyboardKey.numpadDecimal: 110,
  PhysicalKeyboardKey.numpadDivide: 111,
  // F1-F12
  PhysicalKeyboardKey.f1: 112,
  PhysicalKeyboardKey.f2: 113,
  PhysicalKeyboardKey.f3: 114,
  PhysicalKeyboardKey.f4: 115,
  PhysicalKeyboardKey.f5: 116,
  PhysicalKeyboardKey.f6: 117,
  PhysicalKeyboardKey.f7: 118,
  PhysicalKeyboardKey.f8: 119,
  PhysicalKeyboardKey.f9: 120,
  PhysicalKeyboardKey.f10: 121,
  PhysicalKeyboardKey.f11: 122,
  PhysicalKeyboardKey.f12: 123,
  // Punctuation
  PhysicalKeyboardKey.semicolon: 186,
  PhysicalKeyboardKey.equal: 187,
  PhysicalKeyboardKey.comma: 188,
  PhysicalKeyboardKey.minus: 189,
  PhysicalKeyboardKey.period: 190,
  PhysicalKeyboardKey.slash: 191,
  PhysicalKeyboardKey.backquote: 192,
  PhysicalKeyboardKey.bracketLeft: 219,
  PhysicalKeyboardKey.backslash: 220,
  PhysicalKeyboardKey.bracketRight: 221,
  PhysicalKeyboardKey.quote: 222,
};
