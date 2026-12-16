// End-to-end: a terminal outside Termaxal runs tmux; a Termaxal shell (no other
// client attached) runs `tmux attach` to the same session. The GUI must size that
// shell like the outside terminal, so tmux draws one window size for both and the
// GUI shows exactly what tmux has (`tmux capture-pane`), also after the outside
// terminal is resized.
// Skipped unless TERMAXAL_E2E_PEER_SHELL is set; run via scripts/e2e_follow_size.sh.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/services/terminal_preferences_service.dart';
import 'package:termaxal_gui/services/terminal_export.dart';
import 'package:termaxal_gui/views/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final shell = int.tryParse(Platform.environment['TERMAXAL_E2E_PEER_SHELL'] ?? '');
  final peerTty = Platform.environment['TERMAXAL_E2E_PEER_TTY'] ?? '';
  final cols = int.tryParse(Platform.environment['TERMAXAL_E2E_PEER_COLS'] ?? '') ?? 0;
  final rows = int.tryParse(Platform.environment['TERMAXAL_E2E_PEER_ROWS'] ?? '') ?? 0;

  Future<List<String>> tmuxPane() async {
    final r = await Process.run('tmux', ['-L', 'e2epeer', 'capture-pane', '-p', '-t', 'peer']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final lines = (r.stdout as String).split('\n').map((l) => l.trimRight()).toList();
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  testWidgets('GUI sizes a shared tmux session like the outside terminal', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // Start from the default (keep the other terminal's size) and restore the
    // saved preference afterwards.
    final savedTakeOver = TerminalPreferencesService.tmuxTakeOver;
    await tester.runAsync(() => TerminalPreferencesService.setTmuxTakeOver(false));
    addTearDown(() => TerminalPreferencesService.setTmuxTakeOver(savedTakeOver));

    final client = TermaxalClient();
    await tester.runAsync(() => client.connect(sock));
    await tester.pumpWidget(MaterialApp(
      home: TerminalScreen(client: client, initialShellId: shell, initialHost: 'local'),
    ));
    Future<void> settle(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    final term = tester.widget<TerminalView>(find.byType(TerminalView)).terminal;

    Future<void> check(String label, int wantCols, int wantRows) async {
      final shells = await tester.runAsync(() => client.listShells()) ?? [];
      final me = shells.where((x) => x.id == shell).first;
      final clients = await tester.runAsync(() => Process.run(
          'tmux', ['-L', 'e2epeer', 'list-clients', '-F', '#{client_tty} #{client_width}x#{client_height}']));
      // ignore: avoid_print
      print('$label: grid=${term.viewWidth}x${term.viewHeight} pty=${me.cols}x${me.rows} '
          'peer=${me.tmuxPeerCols}x${me.tmuxPeerRows} clients: ${clients?.stdout}');
      expect(me.attachedClients, 1);
      expect(me.tmuxPeerCols, wantCols);
      expect(me.tmuxPeerRows, wantRows);
      expect(term.viewWidth, wantCols);
      expect(term.viewHeight, wantRows);
      expect(me.cols, wantCols, reason: 'the PTY must be sized like the outside terminal');
      expect(me.rows, wantRows);

      final pane = await tester.runAsync(tmuxPane) ?? [];
      final screen = TerminalExport.renderScreen(term).split('\n').map((l) => l.trimRight()).toList();
      expect(pane, isNotEmpty);
      for (var i = 0; i < pane.length; i++) {
        expect(screen[i], pane[i], reason: '$label: row $i differs\nGUI : ${screen[i]}\ntmux: ${pane[i]}');
      }
    }

    await settle(16);
    await check('attached', cols, rows);

    // The outside terminal is resized: tmux follows it, and so must the GUI.
    final r = await tester.runAsync(
        () => Process.run('stty', ['-F', peerTty, 'cols', '${cols + 31}', 'rows', '${rows + 4}']));
    expect(r?.exitCode, 0, reason: '${r?.stderr}');
    await settle(12);
    await check('resized', cols + 31, rows + 4);

    // Take over: the GUI becomes its own tmux client at its window's size, and tmux
    // draws the window at that size.
    await tester.tap(find.text('tmux: shared · take over'));
    await settle(10);
    final shells = await tester.runAsync(() => client.listShells()) ?? [];
    final me = shells.where((x) => x.id == shell).first;
    final win = await tester.runAsync(
        () => Process.run('tmux', ['-L', 'e2epeer', 'display', '-p', '-t', 'peer', '#{window_width}x#{window_height}']));
    // ignore: avoid_print
    print('taken over: grid=${term.viewWidth}x${term.viewHeight} pty=${me.cols}x${me.rows} window=${win?.stdout}');
    expect(term.viewWidth, isNot(cols + 31));
    expect(me.cols, term.viewWidth);
    expect(me.rows, term.viewHeight);
    // The window is the client minus tmux's status line.
    expect((win?.stdout as String).trim(), '${term.viewWidth}x${term.viewHeight - 1}');
    final pane = await tester.runAsync(tmuxPane) ?? [];
    final screen = TerminalExport.renderScreen(term).split('\n').map((l) => l.trimRight()).toList();
    for (var i = 0; i < pane.length; i++) {
      expect(screen[i], pane[i], reason: 'taken over: row $i differs');
    }
    expect(me.tmuxPeerCols, cols + 31, reason: 'the other terminal itself keeps its size');
    expect(find.text('tmux: taken over · keep other size'), findsOneWidget);

    // And back: the other terminal's size again.
    await tester.tap(find.text('tmux: taken over · keep other size'));
    await settle(10);
    await check('followed again', cols + 31, rows + 4);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => client.disconnect());
  }, skip: sock == null || shell == null);
}
