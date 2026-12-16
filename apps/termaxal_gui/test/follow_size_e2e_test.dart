// End-to-end check of "follow the local terminal's size" against a real daemon.
// Skipped unless TERMAXAL_E2E_SOCKET and TERMAXAL_E2E_SHELL are set; see
// scripts/e2e_follow_size.sh, which starts an isolated daemon, attaches a
// pseudo-terminal of a known size with the CLI, and then runs this test.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final shell = int.tryParse(Platform.environment['TERMAXAL_E2E_SHELL'] ?? '');
  final wantCols = int.tryParse(Platform.environment['TERMAXAL_E2E_COLS'] ?? '');
  final wantRows = int.tryParse(Platform.environment['TERMAXAL_E2E_ROWS'] ?? '');
  final marker = Platform.environment['TERMAXAL_E2E_MARKER'] ?? '';

  testWidgets('GUI keeps the attached local terminal\'s grid and scales to fit', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final client = TermaxalClient();
    await tester.runAsync(() => client.connect(sock));
    await tester.pumpWidget(MaterialApp(
      home: TerminalScreen(client: client, initialShellId: shell, initialHost: 'local'),
    ));

    Future<void> settle(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    await settle(20);

    final view = tester.widget<TerminalView>(find.byType(TerminalView));
    final term = view.terminal;
    final box = tester.getSize(find.byType(TerminalView));
    // ignore: avoid_print
    print('grid=${term.viewWidth}x${term.viewHeight} autoResize=${view.autoResize} '
        'font=${view.textStyle.fontSize.toStringAsFixed(2)} box=$box');

    expect(view.autoResize, isFalse, reason: 'should follow the attached terminal, not auto-fit');
    expect(term.viewWidth, wantCols);
    expect(term.viewHeight, wantRows);

    // The whole grid is visible: it fills one dimension of the area and is centred.
    final area = tester.getRect(find.byType(InteractiveViewer)).deflate(8);
    final grid = tester.getRect(find.byType(TerminalView));
    expect(grid.width <= area.width + 0.01 && grid.height <= area.height + 0.01, isTrue);
    expect(
      (area.width - grid.width) < area.width * 0.03 || (area.height - grid.height) < area.height * 0.03,
      isTrue,
      reason: 'grid $grid should fill the width or the height of $area',
    );
    expect((grid.center - area.center).distance, lessThan(1.0));

    List<String> markerLines() => [
          for (var i = 0; i < term.buffer.lines.length; i++) term.buffer.lines[i].getText().trimRight(),
        ].where((l) => l.contains(marker.substring(0, 20)) && !l.contains('printf')).toList();

    // The marker is longer than the grid, so it wraps here exactly as it does in
    // the attached terminal.
    expect(marker.length, greaterThan(wantCols!));
    expect(markerLines().any((l) => l.contains(marker)), isFalse);

    // The local terminal is made wider (the CLI sends this on SIGWINCH). The GUI
    // must follow and re-wrap what is already on screen, as that terminal does.
    final wide = marker.length + 20;
    await tester.runAsync(() => client.call('shell.resize', {'shell_id': shell, 'cols': wide, 'rows': wantRows}));
    await settle(12);
    // ignore: avoid_print
    print('after widen: grid=${term.viewWidth}x${term.viewHeight} marker lines: ${markerLines().map((l) => l.length).toList()}');
    expect(term.viewWidth, wide);
    expect(markerLines().any((l) => l.contains(marker)), isTrue,
        reason: 'the ${marker.length}-char line must be un-wrapped once the grid is $wide wide');
    final grid2 = tester.getRect(find.byType(TerminalView));
    expect(grid2.width <= area.width + 0.01 && grid2.height <= area.height + 0.01, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => client.disconnect());
  }, skip: sock == null || shell == null);
}
