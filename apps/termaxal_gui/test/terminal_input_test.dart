import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/terminal_input.dart';
import 'package:xterm/xterm.dart';

/// Everything the terminal would send to the shell.
class _Out {
  _Out(this.t) {
    t.onOutput = sent.add;
  }
  final Terminal t;
  final sent = <String>[];
  String take() {
    final s = sent.join();
    sent.clear();
    return s;
  }
}

String _key(
  Terminal t,
  TerminalKey key, {
  bool shift = false,
  bool alt = false,
  bool ctrl = false,
}) {
  final o = _Out(t);
  t.keyInput(key, shift: shift, alt: alt, ctrl: ctrl);
  return o.take();
}

void main() {
  group('key encoder', () {
    late TermaxalTerminal t;
    setUp(() => t = TermaxalTerminal(platform: TerminalTargetPlatform.linux, inputHandler: TermaxalKeyEncoder(isAltGr: () => false)));

    test('Enter, Tab, Backspace, Escape', () {
      expect(_key(t, TerminalKey.enter), '\r');
      expect(_key(t, TerminalKey.numpadEnter), '\r');
      expect(_key(t, TerminalKey.enter, shift: true), '\r'); // not ESC O M
      expect(_key(t, TerminalKey.enter, ctrl: true), '\r');
      expect(_key(t, TerminalKey.enter, alt: true), '\x1b\r');
      expect(_key(t, TerminalKey.tab), '\t');
      expect(_key(t, TerminalKey.tab, shift: true), '\x1b[Z');
      expect(_key(t, TerminalKey.backspace), '\x7f');
      expect(_key(t, TerminalKey.backspace, ctrl: true), '\b');
      expect(_key(t, TerminalKey.backspace, alt: true), '\x1b\x7f'); // not ^W
      expect(_key(t, TerminalKey.escape), '\x1b');
    });

    test('Ctrl and Alt with letters', () {
      expect(_key(t, TerminalKey.keyC, ctrl: true), '\x03');
      expect(_key(t, TerminalKey.keyA, ctrl: true), '\x01');
      expect(_key(t, TerminalKey.keyZ, ctrl: true), '\x1a');
      expect(_key(t, TerminalKey.keyC, ctrl: true, shift: true), '\x03');
      expect(_key(t, TerminalKey.keyB, alt: true), '\x1bb'); // lower case, not ESC B
      expect(_key(t, TerminalKey.keyB, alt: true, shift: true), '\x1bB');
      expect(_key(t, TerminalKey.keyX, ctrl: true, alt: true), '\x1b\x18');
      // Plain letters type through the text input.
      expect(_key(t, TerminalKey.keyA), '');
      expect(_key(t, TerminalKey.keyA, shift: true), '');
    });

    test('Ctrl with symbols and digits', () {
      expect(_key(t, TerminalKey.space, ctrl: true), '\x00');
      expect(_key(t, TerminalKey.space, alt: true), '\x1b ');
      expect(_key(t, TerminalKey.bracketLeft, ctrl: true), '\x1b');
      expect(_key(t, TerminalKey.backslash, ctrl: true), '\x1c');
      expect(_key(t, TerminalKey.bracketRight, ctrl: true), '\x1d');
      expect(_key(t, TerminalKey.slash, ctrl: true), '\x1f');
      expect(_key(t, TerminalKey.minus, ctrl: true), '\x1f');
      expect(_key(t, TerminalKey.digit2, ctrl: true), '\x00');
      expect(_key(t, TerminalKey.digit6, ctrl: true), '\x1e');
      expect(_key(t, TerminalKey.digit8, ctrl: true), '\x7f');
      expect(_key(t, TerminalKey.period, alt: true), '\x1b.');
      expect(_key(t, TerminalKey.digit1, alt: true), '\x1b1');
      expect(_key(t, TerminalKey.digit1, ctrl: true), ''); // nothing to send
    });

    test('arrows follow the cursor-key mode and carry modifiers', () {
      expect(_key(t, TerminalKey.arrowUp), '\x1b[A');
      expect(_key(t, TerminalKey.arrowLeft), '\x1b[D');
      expect(_key(t, TerminalKey.home), '\x1b[H');
      expect(_key(t, TerminalKey.end), '\x1b[F');
      t.write('\x1b[?1h'); // DECCKM, as vim / less / htop set it
      expect(_key(t, TerminalKey.arrowUp), '\x1bOA');
      expect(_key(t, TerminalKey.home), '\x1bOH');
      t.write('\x1b[?1l');
      expect(_key(t, TerminalKey.arrowUp, shift: true), '\x1b[1;2A'); // not the text "scrollLineUp"
      expect(_key(t, TerminalKey.arrowDown, shift: true), '\x1b[1;2B');
      expect(_key(t, TerminalKey.arrowLeft, shift: true), '\x1b[1;2D');
      expect(_key(t, TerminalKey.arrowRight, alt: true), '\x1b[1;3C'); // not the Ctrl code
      expect(_key(t, TerminalKey.arrowUp, alt: true), '\x1b[1;3A');
      expect(_key(t, TerminalKey.arrowRight, ctrl: true), '\x1b[1;5C');
      expect(_key(t, TerminalKey.arrowUp, ctrl: true, shift: true), '\x1b[1;6A');
      expect(_key(t, TerminalKey.end, ctrl: true), '\x1b[1;5F');
    });

    test('editing and function keys', () {
      expect(_key(t, TerminalKey.insert), '\x1b[2~');
      expect(_key(t, TerminalKey.delete), '\x1b[3~');
      expect(_key(t, TerminalKey.delete, ctrl: true), '\x1b[3;5~');
      expect(_key(t, TerminalKey.pageUp), '\x1b[5~');
      expect(_key(t, TerminalKey.pageDown, shift: true), '\x1b[6;2~'); // not "scrollPageDown"
      expect(_key(t, TerminalKey.f1), '\x1bOP');
      expect(_key(t, TerminalKey.f4), '\x1bOS');
      expect(_key(t, TerminalKey.f1, ctrl: true), '\x1b[1;5P');
      expect(_key(t, TerminalKey.f5), '\x1b[15~');
      expect(_key(t, TerminalKey.f12, shift: true), '\x1b[24;2~');
    });

    test('macOS: Option composes characters, Option+arrows move by word', () {
      final mac = TermaxalTerminal(platform: TerminalTargetPlatform.macos);
      expect(_key(mac, TerminalKey.keyB, alt: true), '');
      expect(_key(mac, TerminalKey.arrowLeft, alt: true), '\x1bb');
      expect(_key(mac, TerminalKey.arrowRight, alt: true), '\x1bf');
      expect(_key(mac, TerminalKey.keyC, ctrl: true), '\x03');
    });

    test('AltGr types layout characters', () {
      final altGr = TermaxalTerminal(
        platform: TerminalTargetPlatform.windows,
        inputHandler: TermaxalKeyEncoder(isAltGr: () => true),
      );
      expect(_key(altGr, TerminalKey.keyQ, ctrl: true, alt: true), ''); // "@" on German layouts
      expect(_key(altGr, TerminalKey.keyC, ctrl: true), '\x03');
    });
  });

  group('text input', () {
    test('Enter from a soft keyboard and pasted newlines are CR', () {
      final t = TermaxalTerminal();
      final o = _Out(t);
      t.textInput('\n');
      expect(o.take(), '\r');
      t.textInput('ls\n');
      expect(o.take(), 'ls\r');
      t.paste('a\r\nb\nc');
      expect(o.take(), 'a\rb\rc');
      t.write('\x1b[?2004h');
      t.paste('x\ny');
      expect(o.take(), '\x1b[200~x\ry\x1b[201~');
    });

    test('Ctrl+J from the keyboard stays LF', () {
      final t = TermaxalTerminal();
      expect(_key(t, TerminalKey.keyJ, ctrl: true), '\n');
    });
  });

  group('sticky Ctrl/Alt', () {
    late ModifierLatch latch;
    late TermaxalTerminal t;
    late _Out o;
    setUp(() {
      latch = ModifierLatch();
      t = TermaxalTerminal(platform: TerminalTargetPlatform.android, latch: latch);
      o = _Out(t);
    });

    test('armed Ctrl applies to the next character, once', () {
      latch.cycle(isCtrl: true);
      t.textInput('c');
      expect(o.take(), '\x03');
      expect(latch.ctrl, 0);
      t.textInput('c');
      expect(o.take(), 'c');
    });

    test('locked Ctrl stays on', () {
      latch.cycle(isCtrl: true);
      latch.cycle(isCtrl: true);
      t.textInput('a');
      t.textInput('e');
      expect(o.take(), '\x01\x05');
      expect(latch.ctrl, 2);
    });

    test('Alt keeps the case the soft keyboard typed', () {
      latch.cycle(isCtrl: false);
      // TerminalView first offers "B" as keyB, then falls back to textInput.
      expect(t.keyInput(TerminalKey.keyB), isFalse);
      t.textInput('B');
      expect(o.take(), '\x1bB');
      expect(latch.alt, 0);
    });

    test('applies to special keys with the right encoding', () {
      latch.cycle(isCtrl: true);
      t.keyInput(TerminalKey.arrowLeft);
      expect(o.take(), '\x1b[1;5D');
      latch.cycle(isCtrl: false);
      t.keyInput(TerminalKey.backspace);
      expect(o.take(), '\x1b\x7f');
      latch.cycle(isCtrl: true);
      t.textInput(' ');
      expect(o.take(), '\x00');
      latch.cycle(isCtrl: true);
      t.textInput('[');
      expect(o.take(), '\x1b');
    });

    test('a multi-character insert keeps the latch for the next key', () {
      latch.cycle(isCtrl: true);
      t.textInput('hello');
      expect(o.take(), 'hello');
      expect(latch.ctrl, 1);
    });

    test('paste, mouse wheel and terminal replies do not use it', () {
      latch.cycle(isCtrl: false);
      t.paste('x');
      expect(o.take(), 'x');
      t.withoutLatch(() => t.keyInput(TerminalKey.arrowUp));
      expect(o.take(), '\x1b[A');
      t.write('\x1b[6n'); // cursor position query
      expect(o.take(), '\x1b[1;1R');
      expect(latch.alt, 1);
    });
  });

  group('TerminalView', () {
    Future<(_Out, TermaxalTerminal)> pump(WidgetTester tester) async {
      final t = TermaxalTerminal(platform: TerminalTargetPlatform.linux);
      final o = _Out(t);
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(800, 600)),
          child: TerminalView(t, autofocus: true),
        ),
      ));
      await tester.pump();
      return (o, t);
    }

    testWidgets('hardware keys reach the shell as an xterm sends them', (tester) async {
      final (o, _) = await pump(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(o.take(), '\r');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(o.take(), '\x03\x1d');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(o.take(), '\x1b[1;2A\r');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      expect(o.take(), '\x1bf\x1b\x7f');
    });

    testWidgets('soft-keyboard newline is Enter', (tester) async {
      final (o, _) = await pump(tester);
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'ls\n',
        selection: TextSelection.collapsed(offset: 3),
      ));
      await tester.pump();
      expect(o.take(), 'ls\r');
    });
  });
}
