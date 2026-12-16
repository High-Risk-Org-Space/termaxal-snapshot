// End-to-end: a Termaxal shell joins a tmux session that a smaller terminal also
// has open, through a wrapper the daemon can't see past (like tmux on an SSH host),
// so the daemon reports no tmux peer. When the other terminal sets the window's
// size, tmux fills the rest of the GUI with dots; the GUI must size itself like
// tmux's window instead, show it whole, and get its own size back once tmux is
// detached.
// Skipped unless TERMAXAL_E2E_FILL_SHELL is set; run via scripts/e2e_follow_size.sh.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/models/models.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/services/terminal_export.dart';
import 'package:termaxal_gui/services/terminal_preferences_service.dart';
import 'package:termaxal_gui/views/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final shell = int.tryParse(Platform.environment['TERMAXAL_E2E_FILL_SHELL'] ?? '');
  final otherTty = Platform.environment['TERMAXAL_E2E_FILL_TTY'] ?? '';

  Future<String> tmux(List<String> args) async {
    final r = await Process.run('tmux', ['-L', 'e2efill', ...args]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return (r.stdout as String).trim();
  }

  testWidgets('GUI sizes itself like a tmux window another client set', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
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
    Future<ShellInfo> me() async =>
        (await tester.runAsync(() => client.listShells()) ?? []).firstWhere((x) => x.id == shell);
    List<String> screen() => TerminalExport.renderScreen(term).split('\n');

    await settle(12);
    final viewCols = term.viewWidth, viewRows = term.viewHeight;
    // ignore: avoid_print
    print('attached: grid=${viewCols}x$viewRows clients: ${await tester.runAsync(() => tmux(['list-clients', '-F', '#{client_tty} #{client_width}x#{client_height}']))}');
    expect((await me()).hasTmuxPeer, isFalse, reason: 'the wrapper must hide tmux from the daemon');
    expect(viewCols, greaterThan(64));

    // The other terminal is resized, so tmux sizes the window for it (64x20 with
    // its status line): smaller than the GUI, which would show dots around it.
    final r = await tester.runAsync(() => Process.run('stty', ['-F', otherTty, 'cols', '64', 'rows', '20']));
    expect(r?.exitCode, 0, reason: '${r?.stderr}');
    await settle(12);
    final win = await tester.runAsync(() => tmux(['display', '-p', '-t', 'fill', '#{window_width}x#{window_height}']));
    final info = await me();
    // ignore: avoid_print
    print('fitted: grid=${term.viewWidth}x${term.viewHeight} pty=${info.cols}x${info.rows} window=$win\n${screen().join('\n')}');
    expect(win, '64x19');
    expect(term.viewWidth, 64);
    expect(term.viewHeight, 20);
    expect(info.cols, 64);
    expect(info.rows, 20);
    expect(screen().any((l) => l.contains('··')), isFalse, reason: 'no fill left on screen');
    // Replayed device queries must not be answered into the shell under tmux.
    expect(screen().any((l) => l.contains('1;2c')), isFalse, reason: 'device-attribute reply typed into the shell');
    final pane = (await tester.runAsync(() => tmux(['capture-pane', '-p', '-t', 'fill'])))!.split('\n');
    final shown = screen();
    for (var i = 0; i < pane.length; i++) {
      expect(shown[i].trimRight(), pane[i].trimRight(), reason: 'row $i differs');
    }
    expect(find.text('tmux window: 64 × 20'), findsOneWidget);

    // tmux is detached from the GUI's shell: the view gets its own size back.
    final guiTty = (await tester.runAsync(() => tmux(['list-clients', '-F', '#{client_tty} #{client_width}x#{client_height}'])))!
        .split('\n')
        .firstWhere((l) => !l.startsWith('$otherTty '))
        .split(' ')
        .first;
    await tester.runAsync(() => tmux(['detach-client', '-t', guiTty]));
    await settle(10);
    final after = await me();
    // ignore: avoid_print
    print('detached: grid=${term.viewWidth}x${term.viewHeight} pty=${after.cols}x${after.rows}');
    expect(term.viewWidth, viewCols);
    expect(term.viewHeight, viewRows);
    expect(after.cols, viewCols);
    expect(after.rows, viewRows);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => client.disconnect());
  }, skip: sock == null || shell == null);
}
