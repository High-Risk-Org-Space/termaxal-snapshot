import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/views/terminal_toolkit.dart';
import 'package:xterm/xterm.dart';

String selected(Terminal t, TerminalController c) {
  final r = c.selection;
  if (r == null) return '';
  return t.buffer.getText(r).trimRight();
}

void main() {
  group('links', () {
    test('plain URLs, punctuation trimmed, brackets kept when balanced', () {
      List<String> urls(String s) => findUrls(s).map((m) => m.$3).toList();
      expect(urls('see https://example.com/a?b=1.'), ['https://example.com/a?b=1']);
      expect(urls('(https://en.wikipedia.org/wiki/Foo_(bar))'), ['https://en.wikipedia.org/wiki/Foo_(bar)']);
      expect(urls('"http://x.org/y", www.example.org;'), ['http://x.org/y', 'https://www.example.org']);
      expect(urls('mailto:someone@example.com'), ['mailto:someone@example.com']);
      expect(urls('no links here'), isEmpty);
    });

    test('a URL wrapped over two rows is found from either row', () {
      final t = Terminal()..resize(20, 5);
      t.write('go https://example.com/long/path ok');
      final second = linkAt(t, const CellOffset(3, 1));
      expect(second?.uri, 'https://example.com/long/path');
      expect(linkAt(t, const CellOffset(5, 0))?.uri, 'https://example.com/long/path');
      expect(linkAt(t, const CellOffset(1, 0)), isNull);
    });

    test('OSC 8 hyperlinks map their text to the target', () {
      final t = Terminal()..resize(40, 5);
      final links = HyperlinkTracker(t);
      t.onPrivateOSC = (code, args) {
        if (code == '8') links.handle(args);
      };
      t.write('see \x1b]8;;https://example.com/doc\x1b\\the docs\x1b]8;;\x1b\\ now');
      final l = linkAt(t, const CellOffset(6, 0), hyperlinks: links);
      expect(l?.uri, 'https://example.com/doc');
      expect(l?.explicit, isTrue);
      expect(linkAt(t, const CellOffset(13, 0), hyperlinks: links), isNull);
    });
  });

  test('OSC 52 parsing and reply', () {
    expect(Osc52.parse(['c', base64.encode(utf8.encode('héllo'))])?.text, 'héllo');
    expect(Osc52.parse(['c', '?'])?.read, isTrue);
    expect(Osc52.parse(['c', '!!notbase64']), isNull);
    expect(Osc52.reply('hi'), '\x1b]52;c;aGk=\x07');
  });

  test('find covers wrapped lines and is case-insensitive by default', () {
    final t = Terminal()..resize(10, 5);
    t.write('alpha Needle beta\r\nneedle\r\n');
    final m = findInBuffer(t.buffer, 'needle');
    expect(m.length, 2);
    expect(m.first.begin.y, 0);
    expect(m.first.end.y, 1, reason: 'the first match spans the wrap');
    expect(findInBuffer(t.buffer, 'Needle', caseSensitive: true).length, 1);
  });

  group('pointer', () {
    late Terminal terminal;
    late TerminalController controller;
    late ScrollController scroll;
    late GlobalKey<TerminalViewState> viewKey;
    TerminalLink? opened;
    var middle = 0;

    Future<void> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 300);
      tester.view.devicePixelRatio = 1;
      terminal = Terminal(maxLines: 1000);
      controller = TerminalController();
      scroll = ScrollController();
      viewKey = GlobalKey<TerminalViewState>();
      opened = null;
      middle = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TerminalPointerTools(
            terminal: terminal,
            controller: controller,
            scrollController: scroll,
            viewKey: viewKey,
            onOpenLink: (l) => opened = l,
            onMiddleClick: () => middle++,
            child: TerminalView(
              terminal,
              key: viewKey,
              controller: controller,
              scrollController: scroll,
              textStyle: const TerminalStyle(fontSize: 14, height: 1.0),
            ),
          ),
        ),
      ));
      for (var i = 0; i < 200; i++) {
        terminal.write('line ${i.toString().padLeft(3, '0')} https://example.com/$i\r\n');
      }
      await tester.pumpAndSettle();
    }

    Offset cellPos(WidgetTester tester, int col, int screenRow) {
      final r = viewKey.currentState!.renderTerminal;
      final origin = tester.getTopLeft(find.byType(TerminalView));
      return origin + Offset((col + 0.5) * r.cellSize.width, (screenRow + 0.5) * r.cellSize.height);
    }

    testWidgets('dragging past the top keeps scrolling and extends the selection', (tester) async {
      await pump(tester);
      addTearDown(tester.view.reset);
      final before = scroll.offset;
      final r = viewKey.currentState!.renderTerminal;
      final startRow = r.getCellOffset(r.globalToLocal(cellPos(tester, 2, 5))).y;
      final g = await tester.startGesture(cellPos(tester, 2, 5), kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
      await g.moveTo(cellPos(tester, 2, 2));
      await g.moveTo(tester.getTopLeft(find.byType(TerminalView)) - const Offset(-20, 40));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
      await g.up();
      await tester.pump();
      expect(scroll.offset, lessThan(before - 100), reason: 'auto-scrolled up');
      final sel = controller.selection!.normalized;
      expect(sel.end.y, startRow, reason: 'the selection still ends where the drag started');
      expect(sel.begin.y, lessThan(startRow - 10), reason: 'and reaches rows scrolled into view');
    });

    testWidgets('triple click selects the line; shift+click extends', (tester) async {
      await pump(tester);
      addTearDown(tester.view.reset);
      final p = cellPos(tester, 1, 3);
      for (var i = 0; i < 3; i++) {
        await tester.tapAt(p, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 60));
      }
      await tester.pump(const Duration(milliseconds: 500));
      final line = selected(terminal, controller);
      expect(line, startsWith('line '));
      expect(line, contains('https://example.com/'));
      expect(line.contains('\n'), isFalse);

      // Shift+click two rows down extends to there.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(cellPos(tester, 3, 5), kind: PointerDeviceKind.mouse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump(const Duration(milliseconds: 500));
      final ext = selected(terminal, controller).split('\n');
      expect(ext.length, 3);
      expect(ext.last, 'line');
    });

    testWidgets('ctrl+click opens a link; plain click does not', (tester) async {
      await pump(tester);
      addTearDown(tester.view.reset);
      final p = cellPos(tester, 15, 4);
      await tester.tapAt(p, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 500));
      expect(opened, isNull);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(p, kind: PointerDeviceKind.mouse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 500));
      expect(opened?.uri, startsWith('https://example.com/'));
    });

    testWidgets('middle click asks to paste', (tester) async {
      await pump(tester);
      addTearDown(tester.view.reset);
      await tester.tapAt(cellPos(tester, 4, 4), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await tester.pump(const Duration(milliseconds: 500));
      expect(middle, 1);
    });
  });
}
