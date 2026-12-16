// End-to-end check of keyboard input: keys pressed in the terminal screen reach
// the shell's program as the exact bytes an xterm sends. Skipped unless
// TERMAXAL_E2E_SOCKET and TERMAXAL_E2E_KEYS_SHELL are set; see
// scripts/e2e_keys.sh, which starts an isolated daemon and a shell running a
// raw-mode program that prints every read as [hex].
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final shell = int.tryParse(Platform.environment['TERMAXAL_E2E_KEYS_SHELL'] ?? '');

  testWidgets('keys reach the shell as an xterm sends them', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final client = TermaxalClient();
    await tester.runAsync(() => client.connect(sock));
    await tester.pumpWidget(MaterialApp(
      home: TerminalScreen(client: client, initialShellId: shell, initialHost: 'local'),
    ));

    Future<void> settle([int ticks = 4]) async {
      for (var i = 0; i < ticks; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Terminal term() => tester.widget<TerminalView>(find.byType(TerminalView)).terminal;
    String screen() => [
          for (var i = 0; i < term().buffer.lines.length; i++) term().buffer.lines[i].getText(),
        ].join('\n');
    var seen = 0;
    // Bytes the program read since the last call.
    Future<String> received() async {
      await settle();
      final all = RegExp(r'\[([0-9a-f]*)\]').allMatches(screen()).map((m) => m.group(1)!).toList();
      final fresh = all.skip(seen).join();
      seen = all.length;
      return fresh;
    }

    for (var i = 0; i < 40 && !screen().contains('READY'); i++) {
      await settle(1);
    }
    expect(screen(), contains('READY'));
    await tester.tap(find.byType(TerminalView));
    await settle();
    await received();

    Future<String> combo(List<LogicalKeyboardKey> mods, LogicalKeyboardKey key, {String? character}) async {
      for (final m in mods) {
        await tester.sendKeyDownEvent(m);
      }
      await tester.sendKeyEvent(key, character: character);
      for (final m in mods.reversed) {
        await tester.sendKeyUpEvent(m);
      }
      return received();
    }

    const ctrl = LogicalKeyboardKey.controlLeft;
    const alt = LogicalKeyboardKey.altLeft;
    const shift = LogicalKeyboardKey.shiftLeft;

    expect(await combo([], LogicalKeyboardKey.enter), '0d');
    expect(await combo([ctrl], LogicalKeyboardKey.keyC), '03');
    expect(await combo([ctrl], LogicalKeyboardKey.keyD), '04');
    expect(await combo([ctrl], LogicalKeyboardKey.keyV), '16', reason: 'Ctrl+V is ^V outside Windows');
    expect(await combo([ctrl], LogicalKeyboardKey.keyL), '0c');
    expect(await combo([ctrl], LogicalKeyboardKey.bracketRight, character: ']'), '1d');
    expect(await combo([ctrl], LogicalKeyboardKey.backslash, character: '\\'), '1c');
    expect(await combo([ctrl], LogicalKeyboardKey.slash, character: '/'), '1f');
    expect(await combo([ctrl], LogicalKeyboardKey.space), '00');
    expect(await combo([ctrl, shift], LogicalKeyboardKey.digit2, character: '@'), '00');
    expect(await combo([ctrl, shift], LogicalKeyboardKey.minus, character: '_'), '1f');
    expect(await combo([alt], LogicalKeyboardKey.keyB), '1b62');
    expect(await combo([alt], LogicalKeyboardKey.period, character: '.'), '1b2e');
    expect(await combo([alt, shift], LogicalKeyboardKey.digit1, character: '!'), '1b21');
    expect(await combo([alt], LogicalKeyboardKey.backspace), '1b7f');
    expect(await combo([], LogicalKeyboardKey.backspace), '7f');
    expect(await combo([], LogicalKeyboardKey.tab), '09');
    expect(await combo([shift], LogicalKeyboardKey.tab), '1b5b5a');
    expect(await combo([], LogicalKeyboardKey.escape), '1b');
    expect(await combo([shift], LogicalKeyboardKey.arrowUp), '1b5b313b3241'); // ESC[1;2A
    expect(await combo([ctrl], LogicalKeyboardKey.arrowRight), '1b5b313b3543'); // ESC[1;5C
    expect(await combo([alt], LogicalKeyboardKey.arrowLeft), '1b5b313b3344'); // ESC[1;3D
    expect(await combo([], LogicalKeyboardKey.delete), '1b5b337e');
    expect(await combo([], LogicalKeyboardKey.f1), '1b4f50');
    expect(await combo([], LogicalKeyboardKey.f5), '1b5b31357e');
    expect(await combo([shift], LogicalKeyboardKey.enter), '0d');
    expect(await combo([shift], LogicalKeyboardKey.pageUp), '', reason: 'Shift+PgUp scrolls locally');

    // The program switches to application cursor keys (as vim and less do).
    await tester.runAsync(() => client.call('shell.list', {}));
    expect(await combo([ctrl], LogicalKeyboardKey.keyA), '01'); // asks the program for DECCKM
    await settle();
    expect(term().cursorKeysMode, isTrue);
    expect(await combo([], LogicalKeyboardKey.arrowUp), '1b4f41');
    expect(await combo([], LogicalKeyboardKey.home), '1b4f48');

    // Soft keyboard: a newline from the IME is Enter.
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'ok\n',
      selection: TextSelection.collapsed(offset: 3),
    ));
    expect(await received(), '6f6b0d');

    // On-screen bar, when shown: sticky Ctrl, then arrows in the current mode.
    final ctrlButton = find.text('CTRL');
    final barToggle = find.byIcon(Icons.keyboard_alt_outlined);
    if (ctrlButton.evaluate().isEmpty && barToggle.evaluate().isNotEmpty) {
      await tester.tap(barToggle.first);
      await settle();
    }
    if (ctrlButton.evaluate().isNotEmpty) {
      await tester.tap(ctrlButton);
      await settle();
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'c',
        selection: TextSelection.collapsed(offset: 1),
      ));
      expect(await received(), '03');
      await tester.tap(find.text('↑'));
      await settle();
      expect(await received(), '1b4f41');
    }
    // ignore: avoid_print
    print('on-screen bar checked: ${ctrlButton.evaluate().isNotEmpty}');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  }, skip: sock == null || shell == null);
}
