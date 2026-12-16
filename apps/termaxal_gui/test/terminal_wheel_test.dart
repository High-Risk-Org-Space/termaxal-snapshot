import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/views/terminal_wheel.dart';
import 'package:xterm/xterm.dart';

/// Same arrangement as the terminal screen: InteractiveViewer > TerminalWheel > TerminalView.
class _Harness {
  _Harness(this.terminal);
  final Terminal terminal;
  final transform = TransformationController();
  final scroll = ScrollController();
  final viewKey = GlobalKey<TerminalViewState>();
  final output = <String>[];

  Widget build() {
    terminal.onOutput = output.add;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(800, 600)),
        child: InteractiveViewer(
          transformationController: transform,
          minScale: 0.5,
          maxScale: 3.5,
          panEnabled: false,
          scaleFactor: double.infinity,
          boundaryMargin: const EdgeInsets.all(250),
          child: TerminalWheel(
            terminal: terminal,
            viewKey: viewKey,
            onZoom: (f, p) => transform.value = transform.value.clone()..scaleByDouble(f, f, 1, 1),
            child: TerminalView(terminal, key: viewKey, scrollController: scroll, autofocus: false),
          ),
        ),
      ),
    );
  }

  double get zoom => transform.value.entry(0, 0);
}

Future<void> _wheel(WidgetTester tester, double dy) async {
  final center = tester.getCenter(find.byType(TerminalView));
  final pointer = TestPointer(1, PointerDeviceKind.mouse);
  await tester.sendEventToBinding(pointer.hover(center));
  await tester.sendEventToBinding(pointer.scroll(Offset(0, dy)));
  await tester.pump();
}

void main() {
  testWidgets('wheel scrolls the scrollback, not the zoom', (tester) async {
    final h = _Harness(Terminal(maxLines: 1000));
    await tester.pumpWidget(h.build());
    for (var i = 0; i < 200; i++) {
      h.terminal.write('line $i\r\n');
    }
    await tester.pump();
    final bottom = h.scroll.offset;
    expect(bottom, greaterThan(0));

    await _wheel(tester, -120);
    expect(h.scroll.offset, lessThan(bottom));
    expect(h.zoom, 1.0);
  });

  testWidgets('wheel with nothing to scroll does not zoom', (tester) async {
    final h = _Harness(Terminal());
    await tester.pumpWidget(h.build());
    await _wheel(tester, -120);
    await _wheel(tester, 120);
    expect(h.zoom, 1.0);
  });

  testWidgets('Ctrl+wheel zooms and leaves the scrollback alone', (tester) async {
    final h = _Harness(Terminal(maxLines: 1000));
    await tester.pumpWidget(h.build());
    for (var i = 0; i < 200; i++) {
      h.terminal.write('line $i\r\n');
    }
    await tester.pump();
    final bottom = h.scroll.offset;

    await simulateKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await _wheel(tester, -120);
    expect(h.zoom, greaterThan(1.0));
    expect(h.scroll.offset, bottom);
    await _wheel(tester, 120);
    await _wheel(tester, 120);
    expect(h.zoom, lessThan(1.0));
    await simulateKeyUpEvent(LogicalKeyboardKey.controlLeft);

    await _wheel(tester, -120);
    expect(h.scroll.offset, lessThan(bottom));
  });

  test('wheel reports use the standard codes in every encoding', () {
    String report(String modes, TerminalMouseButton b) {
      final out = <String>[];
      final t = Terminal(mouseHandler: const WheelReportFix())..onOutput = out.add;
      t.write(modes);
      t.mouseInput(b, TerminalMouseButtonState.down, const CellOffset(2, 3));
      return out.join();
    }

    expect(report('\x1b[?1000h\x1b[?1006h', TerminalMouseButton.wheelUp), '\x1b[<64;3;4M');
    expect(report('\x1b[?1000h\x1b[?1006h', TerminalMouseButton.wheelDown), '\x1b[<65;3;4M');
    expect(report('\x1b[?1000h', TerminalMouseButton.wheelUp).substring(0, 4), '\x1b[M${String.fromCharCode(96)}');
    expect(report('\x1b[?1000h\x1b[?1006h', TerminalMouseButton.left), '\x1b[<0;3;4M');
  });

  testWidgets('wheel goes to an app that asked for mouse reports (tmux mouse on)', (tester) async {
    final h = _Harness(Terminal(maxLines: 1000, mouseHandler: const WheelReportFix()));
    await tester.pumpWidget(h.build());
    for (var i = 0; i < 200; i++) {
      h.terminal.write('line $i\r\n');
    }
    // Normal screen (as after reattaching to tmux), button-event tracking + SGR.
    h.terminal.write('\x1b[?1002h\x1b[?1006h');
    await tester.pump();
    final bottom = h.scroll.offset;

    await _wheel(tester, -120);
    expect(h.output, hasLength(1), reason: 'one report per wheel notch');
    expect(h.output.single, startsWith('\x1b[<64;'), reason: 'standard wheel-up code');
    h.output.clear();
    await _wheel(tester, 120);
    expect(h.output.single, startsWith('\x1b[<65;'));
    expect(h.scroll.offset, bottom);
    expect(h.zoom, 1.0);

    h.output.clear();
    await simulateKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await _wheel(tester, -120);
    await simulateKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(h.output, isEmpty);
    expect(h.zoom, greaterThan(1.0));
  });
}
