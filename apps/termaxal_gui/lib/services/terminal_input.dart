import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

/// Keyboard → byte encoding for the terminal, xterm-compatible.
///
/// Replaces xterm.dart's default keytab, which leaks Konsole command names as
/// typed text (Shift+Up sent the letters "scrollLineUp"), sends ESC O M for
/// Shift+Enter, Ctrl+W for Alt+Backspace, Ctrl+arrow codes for Alt+arrow,
/// upper-case letters for Alt+letter, reads the keypad mode instead of the
/// cursor-key mode (DECCKM) for arrows, and has no Ctrl+[ \ ] / 2-8 at all.

/// xterm modifier parameter: 1 + Shift(1) + Alt(2) + Ctrl(4).
int _modParam({required bool shift, required bool alt, required bool ctrl}) =>
    1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);

/// The control character Ctrl+[ch] sends (xterm / VT220 conventions), or null
/// when Ctrl does not change [ch]. Control characters map to themselves.
String? ctrlChar(String ch) {
  if (ch.length != 1) return null;
  final c = ch.codeUnitAt(0);
  if (c < 0x20 || c == 0x7f) return ch;
  if (c >= 0x61 && c <= 0x7a) return String.fromCharCode(c - 0x60); // a-z
  if (c >= 0x40 && c <= 0x5f) return String.fromCharCode(c - 0x40); // @ A-Z [ \ ] ^ _
  switch (ch) {
    case ' ':
    case '2':
    case '`':
      return '\x00';
    case '3':
      return '\x1b';
    case '4':
      return '\x1c';
    case '5':
      return '\x1d';
    case '6':
    case '~':
      return '\x1e';
    case '7':
    case '/':
    case '-':
      return '\x1f';
    case '8':
    case '?':
      return '\x7f';
  }
  return null;
}

/// [ch] typed with Ctrl and/or Alt (Alt = ESC prefix), or null when it is not a
/// single character.
String? encodeChar(String ch, {bool ctrl = false, bool alt = false}) {
  if (ch.isEmpty || ch.runes.length != 1) return null;
  var out = ch;
  if (ctrl) out = ctrlChar(ch) ?? ch;
  return alt ? '\x1b$out' : out;
}

/// Newlines as an Enter key sends them: soft keyboards (iOS, some Android IMEs)
/// insert "\n", and pasted text carries LF / CRLF, but a terminal sends CR.
/// LF reaching a raw-mode program is Ctrl+J (fzf: down, nano: justify).
String normalizeNewlines(String text) =>
    text.contains('\n') ? text.replaceAll('\r\n', '\r').replaceAll('\n', '\r') : text;

/// True for AltGr (Ctrl+Alt on Windows, AltGraph elsewhere): the key types a
/// layout character ("@" on German, "{" on French …), not a Meta combination.
bool defaultIsAltGr() {
  final pressed = HardwareKeyboard.instance.logicalKeysPressed;
  if (pressed.contains(LogicalKeyboardKey.altGraph)) return true;
  return !kIsWeb &&
      Platform.isWindows &&
      pressed.contains(LogicalKeyboardKey.altRight) &&
      HardwareKeyboard.instance.isControlPressed;
}

const Map<TerminalKey, String> _unshiftedChar = {
  TerminalKey.digit0: '0',
  TerminalKey.digit1: '1',
  TerminalKey.digit2: '2',
  TerminalKey.digit3: '3',
  TerminalKey.digit4: '4',
  TerminalKey.digit5: '5',
  TerminalKey.digit6: '6',
  TerminalKey.digit7: '7',
  TerminalKey.digit8: '8',
  TerminalKey.digit9: '9',
  TerminalKey.minus: '-',
  TerminalKey.equal: '=',
  TerminalKey.bracketLeft: '[',
  TerminalKey.bracketRight: ']',
  TerminalKey.backslash: '\\',
  TerminalKey.semicolon: ';',
  TerminalKey.quote: "'",
  TerminalKey.backquote: '`',
  TerminalKey.comma: ',',
  TerminalKey.period: '.',
  TerminalKey.slash: '/',
};

/// Keys that type a character (left to the text input unless Ctrl/Alt is held).
bool isPrintableKey(TerminalKey key) =>
    (key.index >= TerminalKey.keyA.index && key.index <= TerminalKey.keyZ.index) ||
    key == TerminalKey.space ||
    key == TerminalKey.intlBackslash ||
    _unshiftedChar.containsKey(key) ||
    (key.index >= TerminalKey.numpadDivide.index && key.index <= TerminalKey.numpadDecimal.index &&
        key != TerminalKey.numpadEnter) ||
    key == TerminalKey.numpadEqual ||
    key == TerminalKey.numpadComma;

class TermaxalKeyEncoder implements TerminalInputHandler {
  const TermaxalKeyEncoder({this.isAltGr = defaultIsAltGr});

  final bool Function() isAltGr;

  static const _cursor = {
    TerminalKey.arrowUp: 'A',
    TerminalKey.arrowDown: 'B',
    TerminalKey.arrowRight: 'C',
    TerminalKey.arrowLeft: 'D',
    TerminalKey.home: 'H',
    TerminalKey.end: 'F',
  };

  static const _tilde = {
    TerminalKey.insert: 2,
    TerminalKey.delete: 3,
    TerminalKey.pageUp: 5,
    TerminalKey.pageDown: 6,
    TerminalKey.f5: 15,
    TerminalKey.f6: 17,
    TerminalKey.f7: 18,
    TerminalKey.f8: 19,
    TerminalKey.f9: 20,
    TerminalKey.f10: 21,
    TerminalKey.f11: 23,
    TerminalKey.f12: 24,
  };

  static const _ss3Function = {
    TerminalKey.f1: 'P',
    TerminalKey.f2: 'Q',
    TerminalKey.f3: 'R',
    TerminalKey.f4: 'S',
  };

  @override
  String? call(TerminalKeyboardEvent event) {
    final key = event.key;
    final shift = event.shift, alt = event.alt, ctrl = event.ctrl;
    final mac = event.platform == TerminalTargetPlatform.macos;
    final m = _modParam(shift: shift, alt: alt, ctrl: ctrl);
    String esc(String s) => alt ? '\x1b$s' : s;

    final cursor = _cursor[key];
    if (cursor != null) {
      // Option+Left/Right on a Mac moves by word, as in Terminal.app.
      if (mac && alt && !ctrl && !shift) {
        if (key == TerminalKey.arrowLeft) return '\x1bb';
        if (key == TerminalKey.arrowRight) return '\x1bf';
      }
      if (m == 1) return event.state.cursorKeysMode ? '\x1bO$cursor' : '\x1b[$cursor';
      return '\x1b[1;$m$cursor';
    }

    final tilde = _tilde[key];
    if (tilde != null) return m == 1 ? '\x1b[$tilde~' : '\x1b[$tilde;$m~';

    final ss3 = _ss3Function[key];
    if (ss3 != null) return m == 1 ? '\x1bO$ss3' : '\x1b[1;$m$ss3';

    switch (key) {
      case TerminalKey.enter:
      case TerminalKey.numpadEnter:
        return esc(event.state.lineFeedMode ? '\r\n' : '\r');
      case TerminalKey.tab:
        return shift ? esc('\x1b[Z') : esc('\t');
      case TerminalKey.backspace:
        return esc(ctrl ? '\b' : '\x7f');
      case TerminalKey.escape:
        return esc('\x1b');
      default:
        break;
    }

    if (!isPrintableKey(key)) return null;

    // Plain and Shift-only keys type text through the text input (keyboard
    // layout, dead keys, IME); AltGr is a layout shift, not a modifier.
    if (!ctrl && !alt) return null;
    if (alt && isAltGr()) return null;
    // Option composes characters on a Mac (é, ©, and @ / { on many layouts).
    if (alt && !ctrl && mac) return null;

    String? ch;
    if (key.index >= TerminalKey.keyA.index && key.index <= TerminalKey.keyZ.index) {
      final code = 0x61 + key.index - TerminalKey.keyA.index;
      ch = String.fromCharCode(shift && !ctrl ? code - 0x20 : code);
    } else if (key == TerminalKey.space) {
      ch = ' ';
    } else if (!shift) {
      // Shifted symbols depend on the layout; the screen resolves those from
      // the key event's character before this point.
      ch = _unshiftedChar[key];
    }
    if (ch == null) return null;
    if (ctrl && ctrlChar(ch) == null) return null; // e.g. Ctrl+1: nothing to send
    return encodeChar(ch, ctrl: ctrl, alt: alt);
  }
}

/// On-screen Ctrl/Alt: off, armed for the next key, or locked on.
class ModifierLatch extends ChangeNotifier {
  int ctrl = 0; // 0 off, 1 next key, 2 locked
  int alt = 0;

  bool get active => ctrl > 0 || alt > 0;

  void cycle({required bool isCtrl}) {
    if (isCtrl) {
      ctrl = (ctrl + 1) % 3;
    } else {
      alt = (alt + 1) % 3;
    }
    notifyListeners();
  }

  /// A key used the modifiers: release the single-shot ones.
  void consume() {
    var changed = false;
    if (ctrl == 1) {
      ctrl = 0;
      changed = true;
    }
    if (alt == 1) {
      alt = 0;
      changed = true;
    }
    if (changed) notifyListeners();
  }
}

/// A [Terminal] whose keyboard input is encoded by [TermaxalKeyEncoder], applies
/// the on-screen Ctrl/Alt [latch] to the next key or character, and sends
/// Enter as CR whatever the soft keyboard or clipboard produced.
class TermaxalTerminal extends Terminal {
  TermaxalTerminal({
    super.maxLines,
    super.platform,
    super.reflowEnabled,
    super.mouseHandler,
    this.latch,
    TerminalInputHandler inputHandler = const TermaxalKeyEncoder(),
  }) : super(inputHandler: inputHandler);

  ModifierLatch? latch;

  int _bypass = 0;
  bool _pasting = false;

  /// Platform default for [Terminal.platform]: Option behaves like macOS only on a Mac.
  static TerminalTargetPlatform get hostPlatform {
    if (kIsWeb) return TerminalTargetPlatform.web;
    if (Platform.isMacOS) return TerminalTargetPlatform.macos;
    if (Platform.isWindows) return TerminalTargetPlatform.windows;
    if (Platform.isAndroid) return TerminalTargetPlatform.android;
    if (Platform.isIOS) return TerminalTargetPlatform.ios;
    return TerminalTargetPlatform.linux;
  }

  ModifierLatch? get _activeLatch => _bypass == 0 && !_pasting && (latch?.active ?? false) ? latch : null;

  /// Input generated by the app rather than typed (wheel → arrows): the
  /// on-screen modifiers stay armed for the user's next key.
  void withoutLatch(void Function() send) {
    _bypass++;
    try {
      send();
    } finally {
      _bypass--;
    }
  }

  @override
  bool keyInput(TerminalKey key, {bool shift = false, bool alt = false, bool ctrl = false}) {
    final l = _activeLatch;
    if (l == null) return super.keyInput(key, shift: shift, alt: alt, ctrl: ctrl);
    // A plain character key: leave it to [textInput], which knows its case
    // and layout (the soft keyboard reports "A" as keyA too).
    if (!ctrl && !alt && isPrintableKey(key)) return false;
    final handled = super.keyInput(key, shift: shift, alt: alt || l.alt > 0, ctrl: ctrl || l.ctrl > 0);
    if (handled) l.consume();
    return handled;
  }

  /// A character typed with hardware Ctrl/Alt held (for keys whose character
  /// depends on the layout, e.g. Alt+. or Ctrl+/). Returns false if it maps to nothing.
  @override
  bool charInput(int charCode, {bool alt = false, bool ctrl = false}) {
    final l = _activeLatch;
    final c = ctrl || (l?.ctrl ?? 0) > 0;
    final a = alt || (l?.alt ?? 0) > 0;
    final ch = String.fromCharCode(charCode);
    if (c && ctrlChar(ch) == null && !a) return false;
    final out = encodeChar(ch, ctrl: c, alt: a);
    if (out == null) return false;
    l?.consume();
    onOutput?.call(out);
    return true;
  }

  @override
  void textInput(String text) {
    if (!lineFeedMode) text = normalizeNewlines(text);
    final l = _activeLatch;
    if (l != null) {
      final out = encodeChar(text, ctrl: l.ctrl > 0, alt: l.alt > 0);
      if (out != null) {
        l.consume();
        super.textInput(out);
        return;
      }
    }
    super.textInput(text);
  }

  /// Cursor position report (reply to CSI 6 n) is 1-based; xterm.dart sends the
  /// 0-based cell, so prompt_toolkit (IPython), fish and `resize` saw the cursor
  /// one row and column up-left of where it is.
  @override
  void sendCursorPosition() {
    onOutput?.call('\x1b[${buffer.cursorY + 1};${buffer.cursorX + 1}R');
  }

  @override
  void paste(String text) {
    _pasting = true;
    try {
      super.paste(normalizeNewlines(text));
    } finally {
      _pasting = false;
    }
  }
}
