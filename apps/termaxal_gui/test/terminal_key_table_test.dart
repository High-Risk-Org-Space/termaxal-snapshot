import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/terminal_input.dart';
import 'package:xterm/xterm.dart';

/// Table-driven coverage of the key encoder. The hand-written cases in
/// terminal_input_test.dart cover representative keys and regressions; these
/// tables sweep whole key families so a single wrong cell is easy to spot.

String _send(
  Terminal t,
  TerminalKey key, {
  bool shift = false,
  bool alt = false,
  bool ctrl = false,
}) {
  final sent = <String>[];
  t.onOutput = sent.add;
  t.keyInput(key, shift: shift, alt: alt, ctrl: ctrl);
  return sent.join();
}

TermaxalTerminal _linux() => TermaxalTerminal(
      platform: TerminalTargetPlatform.linux,
      inputHandler: TermaxalKeyEncoder(isAltGr: () => false),
    );

/// xterm modifier parameter: 1 + Shift(1) + Alt(2) + Ctrl(4).
const _mods = <(String, bool, bool, bool, int)>[
  ('Shift', true, false, false, 2),
  ('Alt', false, true, false, 3),
  ('Alt+Shift', true, true, false, 4),
  ('Ctrl', false, false, true, 5),
  ('Ctrl+Shift', true, false, true, 6),
  ('Ctrl+Alt', false, true, true, 7),
  ('Ctrl+Alt+Shift', true, true, true, 8),
];

void main() {
  late TermaxalTerminal t;
  setUp(() => t = _linux());

  group('Ctrl+letter', () {
    for (var i = 0; i < 26; i++) {
      final key = TerminalKey.values[TerminalKey.keyA.index + i];
      final letter = String.fromCharCode(0x61 + i);
      test('Ctrl+$letter -> 0x${(i + 1).toRadixString(16)}', () {
        final ctrl = String.fromCharCode(i + 1);
        expect(_send(t, key, ctrl: true), ctrl);
        expect(_send(t, key, ctrl: true, shift: true), ctrl, reason: 'Shift does not change Ctrl+letter');
      });
    }
  });

  group('Alt+letter', () {
    for (var i = 0; i < 26; i++) {
      final key = TerminalKey.values[TerminalKey.keyA.index + i];
      final lower = String.fromCharCode(0x61 + i);
      final upper = lower.toUpperCase();
      test('Alt+$lower is ESC + lower case, Alt+Shift is ESC + upper case', () {
        expect(_send(t, key, alt: true), '\x1b$lower');
        expect(_send(t, key, alt: true, shift: true), '\x1b$upper');
        expect(_send(t, key, alt: true, ctrl: true), '\x1b${String.fromCharCode(i + 1)}');
      });
    }
  });

  group('plain and Shift letters are left to the text input', () {
    for (var i = 0; i < 26; i++) {
      final key = TerminalKey.values[TerminalKey.keyA.index + i];
      test(String.fromCharCode(0x61 + i), () {
        expect(_send(t, key), '');
        expect(_send(t, key, shift: true), '');
      });
    }
  });

  group('cursor keys', () {
    const keys = <(String, TerminalKey, String)>[
      ('Up', TerminalKey.arrowUp, 'A'),
      ('Down', TerminalKey.arrowDown, 'B'),
      ('Right', TerminalKey.arrowRight, 'C'),
      ('Left', TerminalKey.arrowLeft, 'D'),
      ('Home', TerminalKey.home, 'H'),
      ('End', TerminalKey.end, 'F'),
    ];
    for (final (name, key, final_) in keys) {
      test('$name, normal cursor mode', () {
        expect(_send(t, key), '\x1b[$final_');
        for (final (label, shift, alt, ctrl, m) in _mods) {
          expect(_send(t, key, shift: shift, alt: alt, ctrl: ctrl), '\x1b[1;$m$final_', reason: label);
        }
      });
      test('$name, application cursor mode (DECCKM)', () {
        t.write('\x1b[?1h');
        expect(_send(t, key), '\x1bO$final_');
        // Modified keys use CSI form in both modes.
        for (final (label, shift, alt, ctrl, m) in _mods) {
          expect(_send(t, key, shift: shift, alt: alt, ctrl: ctrl), '\x1b[1;$m$final_', reason: label);
        }
      });
    }
    test('leaving application mode restores CSI', () {
      t.write('\x1b[?1h');
      t.write('\x1b[?1l');
      expect(_send(t, TerminalKey.arrowUp), '\x1b[A');
    });
  });

  group('Insert/Delete/PageUp/PageDown', () {
    const keys = <(String, TerminalKey, int)>[
      ('Insert', TerminalKey.insert, 2),
      ('Delete', TerminalKey.delete, 3),
      ('PageUp', TerminalKey.pageUp, 5),
      ('PageDown', TerminalKey.pageDown, 6),
    ];
    for (final (name, key, n) in keys) {
      test(name, () {
        expect(_send(t, key), '\x1b[$n~');
        for (final (label, shift, alt, ctrl, m) in _mods) {
          expect(_send(t, key, shift: shift, alt: alt, ctrl: ctrl), '\x1b[$n;$m~', reason: label);
        }
        // Not affected by the cursor-key mode.
        t.write('\x1b[?1h');
        expect(_send(t, key), '\x1b[$n~');
      });
    }
  });

  group('function keys', () {
    const ss3 = <(String, TerminalKey, String)>[
      ('F1', TerminalKey.f1, 'P'),
      ('F2', TerminalKey.f2, 'Q'),
      ('F3', TerminalKey.f3, 'R'),
      ('F4', TerminalKey.f4, 'S'),
    ];
    for (final (name, key, c) in ss3) {
      test(name, () {
        expect(_send(t, key), '\x1bO$c');
        for (final (label, shift, alt, ctrl, m) in _mods) {
          expect(_send(t, key, shift: shift, alt: alt, ctrl: ctrl), '\x1b[1;$m$c', reason: label);
        }
      });
    }
    const tilde = <(String, TerminalKey, int)>[
      ('F5', TerminalKey.f5, 15),
      ('F6', TerminalKey.f6, 17),
      ('F7', TerminalKey.f7, 18),
      ('F8', TerminalKey.f8, 19),
      ('F9', TerminalKey.f9, 20),
      ('F10', TerminalKey.f10, 21),
      ('F11', TerminalKey.f11, 23),
      ('F12', TerminalKey.f12, 24),
    ];
    for (final (name, key, n) in tilde) {
      test(name, () {
        expect(_send(t, key), '\x1b[$n~');
        for (final (label, shift, alt, ctrl, m) in _mods) {
          expect(_send(t, key, shift: shift, alt: alt, ctrl: ctrl), '\x1b[$n;$m~', reason: label);
        }
      });
    }
  });

  group('Ctrl+symbol/digit', () {
    const table = <(String, TerminalKey, String?)>[
      ('space', TerminalKey.space, '\x00'),
      ('2', TerminalKey.digit2, '\x00'),
      ('3', TerminalKey.digit3, '\x1b'),
      ('4', TerminalKey.digit4, '\x1c'),
      ('5', TerminalKey.digit5, '\x1d'),
      ('6', TerminalKey.digit6, '\x1e'),
      ('7', TerminalKey.digit7, '\x1f'),
      ('8', TerminalKey.digit8, '\x7f'),
      ('[', TerminalKey.bracketLeft, '\x1b'),
      ('\\', TerminalKey.backslash, '\x1c'),
      (']', TerminalKey.bracketRight, '\x1d'),
      ('/', TerminalKey.slash, '\x1f'),
      ('-', TerminalKey.minus, '\x1f'),
      ('`', TerminalKey.backquote, '\x00'),
      // Nothing to send: Ctrl does not change these.
      ('0', TerminalKey.digit0, null),
      ('1', TerminalKey.digit1, null),
      ('9', TerminalKey.digit9, null),
      ('=', TerminalKey.equal, null),
      (';', TerminalKey.semicolon, null),
      (',', TerminalKey.comma, null),
      ('.', TerminalKey.period, null),
    ];
    for (final (name, key, expected) in table) {
      test('Ctrl+$name', () => expect(_send(t, key, ctrl: true), expected ?? ''));
    }
    test('Alt+symbol/digit is ESC-prefixed', () {
      expect(_send(t, TerminalKey.digit0, alt: true), '\x1b0');
      expect(_send(t, TerminalKey.period, alt: true), '\x1b.');
      expect(_send(t, TerminalKey.slash, alt: true), '\x1b/');
      expect(_send(t, TerminalKey.space, alt: true), '\x1b ');
    });
  });

  group('Enter/Tab/Backspace/Escape modifiers', () {
    test('Enter honours LNM (new line mode)', () {
      t.write('\x1b[20h');
      expect(_send(t, TerminalKey.enter), '\r\n');
      t.write('\x1b[20l');
      expect(_send(t, TerminalKey.enter), '\r');
    });
    test('Alt prefixes ESC', () {
      expect(_send(t, TerminalKey.escape, alt: true), '\x1b\x1b');
      expect(_send(t, TerminalKey.tab, alt: true), '\x1b\t');
      expect(_send(t, TerminalKey.tab, alt: true, shift: true), '\x1b\x1b[Z');
    });
  });

  group('ctrlChar', () {
    test('letters, either case', () {
      for (var i = 0; i < 26; i++) {
        final expected = String.fromCharCode(i + 1);
        expect(ctrlChar(String.fromCharCode(0x61 + i)), expected);
        expect(ctrlChar(String.fromCharCode(0x41 + i)), expected);
      }
    });
    test('punctuation row', () {
      expect(ctrlChar('@'), '\x00');
      expect(ctrlChar('['), '\x1b');
      expect(ctrlChar('\\'), '\x1c');
      expect(ctrlChar(']'), '\x1d');
      expect(ctrlChar('^'), '\x1e');
      expect(ctrlChar('_'), '\x1f');
      expect(ctrlChar('?'), '\x7f');
      expect(ctrlChar('~'), '\x1e');
      expect(ctrlChar('/'), '\x1f');
    });
    test('control characters map to themselves', () {
      expect(ctrlChar('\x03'), '\x03');
      expect(ctrlChar('\r'), '\r');
      expect(ctrlChar('\x7f'), '\x7f');
    });
    test('no mapping', () {
      for (final c in ['1', '0', '9', '!', '#', '=', 'é', '']) {
        expect(ctrlChar(c), isNull, reason: c);
      }
      expect(ctrlChar('ab'), isNull);
    });
  });

  group('encodeChar', () {
    test('plain, Ctrl, Alt, both', () {
      expect(encodeChar('a'), 'a');
      expect(encodeChar('a', ctrl: true), '\x01');
      expect(encodeChar('a', alt: true), '\x1ba');
      expect(encodeChar('a', ctrl: true, alt: true), '\x1b\x01');
    });
    test('Ctrl with an unmapped character leaves it unchanged', () {
      expect(encodeChar('1', ctrl: true), '1');
      expect(encodeChar('1', ctrl: true, alt: true), '\x1b1');
    });
    test('multi-character and empty input is not encoded', () {
      expect(encodeChar(''), isNull);
      expect(encodeChar('ab'), isNull);
      expect(encodeChar('ab', ctrl: true), isNull);
    });
    test('a non-BMP character counts as one', () {
      expect(encodeChar('😀', alt: true), '\x1b😀');
    });
  });

  group('normalizeNewlines', () {
    const table = <(String, String)>[
      ('', ''),
      ('abc', 'abc'),
      ('\n', '\r'),
      ('\r', '\r'),
      ('\r\n', '\r'),
      ('a\nb', 'a\rb'),
      ('a\r\nb', 'a\rb'),
      ('a\n\nb', 'a\r\rb'),
      ('a\r\n\r\nb', 'a\r\rb'),
      ('a\rb\nc\r\nd', 'a\rb\rc\rd'),
    ];
    for (final (input, expected) in table) {
      test(input.replaceAll('\r', r'\r').replaceAll('\n', r'\n'), () {
        expect(normalizeNewlines(input), expected);
      });
    }
  });

  group('ModifierLatch transitions', () {
    test('Ctrl cycles off -> next -> locked -> off', () {
      final l = ModifierLatch();
      final seen = <int>[];
      for (var i = 0; i < 4; i++) {
        l.cycle(isCtrl: true);
        seen.add(l.ctrl);
      }
      expect(seen, [1, 2, 0, 1]);
      expect(l.alt, 0, reason: 'Alt is independent');
    });
    test('Alt cycles the same way', () {
      final l = ModifierLatch();
      final seen = <int>[];
      for (var i = 0; i < 4; i++) {
        l.cycle(isCtrl: false);
        seen.add(l.alt);
      }
      expect(seen, [1, 2, 0, 1]);
      expect(l.ctrl, 0);
    });
    test('active reflects either modifier', () {
      final l = ModifierLatch();
      expect(l.active, isFalse);
      l.cycle(isCtrl: false);
      expect(l.active, isTrue);
      l.cycle(isCtrl: false);
      l.cycle(isCtrl: false);
      expect(l.active, isFalse);
    });
    test('consume releases single-shot only, notifying only on change', () {
      final l = ModifierLatch();
      var n = 0;
      l.addListener(() => n++);
      l.consume();
      expect(n, 0, reason: 'nothing to release');
      l.cycle(isCtrl: true); // 1
      l.cycle(isCtrl: false); // 1
      l.cycle(isCtrl: false); // 2 locked
      n = 0;
      l.consume();
      expect((l.ctrl, l.alt), (0, 2));
      expect(n, 1);
      l.consume();
      expect(n, 1, reason: 'locked Alt stays, no change');
    });
    test('cycle notifies listeners', () {
      final l = ModifierLatch();
      var n = 0;
      l.addListener(() => n++);
      l.cycle(isCtrl: true);
      l.cycle(isCtrl: false);
      expect(n, 2);
    });
  });

  group('sticky modifiers through the terminal', () {
    test('single-shot Ctrl on every letter releases after one character', () {
      final l = ModifierLatch();
      final tt = TermaxalTerminal(platform: TerminalTargetPlatform.android, latch: l);
      final sent = <String>[];
      tt.onOutput = sent.add;
      for (var i = 0; i < 26; i++) {
        l.cycle(isCtrl: true);
        tt.textInput(String.fromCharCode(0x61 + i));
        expect(l.ctrl, 0);
      }
      expect(sent.join(), List.generate(26, (i) => String.fromCharCode(i + 1)).join());
    });
    test('Ctrl+Alt together: ESC + control char, both released', () {
      final l = ModifierLatch();
      final tt = TermaxalTerminal(platform: TerminalTargetPlatform.android, latch: l);
      final sent = <String>[];
      tt.onOutput = sent.add;
      l.cycle(isCtrl: true);
      l.cycle(isCtrl: false);
      tt.textInput('x');
      expect(sent.join(), '\x1b\x18');
      expect((l.ctrl, l.alt), (0, 0));
    });
    test('locked Alt applies to successive characters and arrows', () {
      final l = ModifierLatch();
      final tt = TermaxalTerminal(platform: TerminalTargetPlatform.android, latch: l);
      final sent = <String>[];
      tt.onOutput = sent.add;
      l.cycle(isCtrl: false);
      l.cycle(isCtrl: false);
      tt.textInput('f');
      tt.textInput('b');
      tt.keyInput(TerminalKey.arrowUp);
      expect(sent.join(), '\x1bf\x1bb\x1b[1;3A');
      expect(l.alt, 2);
    });
    test('charInput honours the latch and releases it', () {
      final l = ModifierLatch();
      final tt = TermaxalTerminal(platform: TerminalTargetPlatform.android, latch: l);
      final sent = <String>[];
      tt.onOutput = sent.add;
      l.cycle(isCtrl: true);
      expect(tt.charInput('/'.codeUnitAt(0)), isTrue);
      expect(sent.join(), '\x1f');
      expect(l.ctrl, 0);
      expect(tt.charInput('1'.codeUnitAt(0), ctrl: true), isFalse, reason: 'no Ctrl mapping');
    });
    test('without a latch the terminal behaves normally', () {
      final tt = TermaxalTerminal(platform: TerminalTargetPlatform.android);
      final sent = <String>[];
      tt.onOutput = sent.add;
      tt.textInput('c');
      expect(sent.join(), 'c');
    });
  });
}
