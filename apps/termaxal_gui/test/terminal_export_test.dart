import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/terminal_export.dart';
import 'package:termaxal_gui/services/terminal_stream.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('escapeSource makes control bytes visible and keeps text', () {
    final bytes = Uint8List.fromList(utf8.encode('a\x1b[1mb\r\n─│\tz\x07\\'));
    expect(TerminalExport.escapeSource(bytes), 'a\\e[1mb\\r\\n\n─│\\tz\\a\\\\');
  });

  test('renderScreen returns exactly the visible rows', () {
    final t = Terminal()..resize(10, 3);
    t.write('l1\r\nl2\r\nl3\r\nl4');
    expect(TerminalExport.renderScreen(t), 'l2\nl3\nl4');
  });

  test('capture header carries grid and extra info', () {
    final t = Terminal()..resize(12, 4);
    final e = TerminalExport.capture(
      terminal: t,
      source: Uint8List.fromList([0x41]),
      sourceTruncated: false,
      info: {'pty size (daemon)': '12 x 4'},
    );
    expect(e.header, contains('# grid: 12 x 4'));
    expect(e.header, contains('# pty size (daemon): 12 x 4'));
    expect(e.header, contains('# source: 1 bytes'));
    expect(e.sourceFile, endsWith('A\n'));
  });

  test('isTerminalReply matches automatic replies only', () {
    for (final r in ['\x1b[?1;2c', '\x1b[>0;95;0c', '\x1b[12;40R', '\x1b[0n', '\x1b[?1;2c\x1b[>0;0;0c',
        '\x1b]11;rgb:0000/0000/0000\x1b\\', '\x1bP>|xterm\x1b\\']) {
      expect(TerminalStreamSession.isTerminalReply(r), isTrue, reason: r);
    }
    for (final k in ['a', 'ls\r', '\x1b[A', '\x1b[1;5C', '\x03', '\x1b[200~c\x1b[201~']) {
      expect(TerminalStreamSession.isTerminalReply(k), isFalse, reason: k);
    }
  });

  test('renderScreen keeps erased cells as blanks (tmux status bar)', () {
    final t = Terminal()..resize(40, 3);
    // As tmux draws its status bar: left part, erase + skip, right part.
    t.write('[daily] 1:agy*\x1b[5X\x1b[5C[0,16]');
    expect(TerminalExport.renderScreen(t).split('\n').first, '[daily] 1:agy*     [0,16]');
  });

  test('renderScreen skips the second cell of wide characters', () {
    final t = Terminal()..resize(20, 2);
    t.write('a漢b');
    expect(TerminalExport.renderScreen(t).split('\n').first, 'a漢b');
  });
}
