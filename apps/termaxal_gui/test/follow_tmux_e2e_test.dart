// End-to-end: a "physical" terminal runs tmux in a shared shell; the GUI attaches,
// and its exported window must match what tmux itself has on screen
// (`tmux capture-pane`), before and after that terminal is resized.
// Skipped unless TERMAXAL_E2E_TMUX_SHELL is set; run via scripts/e2e_follow_size.sh.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/services/terminal_export.dart';
import 'package:termaxal_gui/views/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final shell = int.tryParse(Platform.environment['TERMAXAL_E2E_TMUX_SHELL'] ?? '');
  final cols = int.tryParse(Platform.environment['TERMAXAL_E2E_COLS'] ?? '') ?? 0;
  final rows = int.tryParse(Platform.environment['TERMAXAL_E2E_ROWS'] ?? '') ?? 0;
  final exportDir = (Platform.environment['TERMAXAL_E2E_EXPORT_DIR'] ?? '').isEmpty
      ? null
      : Platform.environment['TERMAXAL_E2E_EXPORT_DIR'];

  Future<List<String>> tmuxPane() async {
    final r = await Process.run('tmux', ['-L', 'e2e', 'capture-pane', '-p', '-t', 'e2e']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final lines = (r.stdout as String).split('\n').map((l) => l.trimRight()).toList();
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  testWidgets('GUI window matches tmux in the followed terminal', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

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

    Future<void> compare(String label) async {
      final pane = await tester.runAsync(tmuxPane) ?? [];
      final screen = TerminalExport.renderScreen(term).split('\n').map((l) => l.trimRight()).toList();
      if (exportDir != null) {
        final export = TerminalExport.capture(
          terminal: term,
          source: Uint8List(0),
          sourceTruncated: false,
          info: {'label': label},
        );
        await tester.runAsync(() => File('$exportDir/$label-window.txt').writeAsString(export.screenFile));
        await tester.runAsync(() => File('$exportDir/$label-tmux.txt').writeAsString('${pane.join('\n')}\n'));
      }
      final paneRows = pane.length;
      final sizes = await tester.runAsync(() => Process.run('tmux', ['-L', 'e2e', 'list-clients', '-F', 'client #{client_tty} #{client_width}x#{client_height}']));
      final win = await tester.runAsync(() => Process.run('tmux', ['-L', 'e2e', 'display', '-p', '-t', 'e2e', 'window #{window_width}x#{window_height} pane #{pane_width}x#{pane_height}']));
      final shells = await tester.runAsync(() => client.listShells()) ?? [];
      final me = shells.where((x) => x.id == shell).first;
      // ignore: avoid_print
      print('$label daemon: ${me.cols}x${me.rows} att=${me.attachedClients} tmux: ${sizes?.stdout}${win?.stdout}');
      // ignore: avoid_print
      print('$label: grid=${term.viewWidth}x${term.viewHeight} paneRows=$paneRows');
      for (var i = 0; i < paneRows; i++) {
        expect(screen[i], pane[i], reason: '$label: row $i differs\nGUI : ${screen[i]}\ntmux: ${pane[i]}');
      }
    }

    await settle(20);
    expect(term.viewWidth, cols);
    expect(term.viewHeight, rows);
    await compare('attached');

    // The physical terminal is resized (its CLI sends this on SIGWINCH): tmux
    // repaints at the new size and the GUI must show the same thing.
    await tester.runAsync(() => client.call('shell.resize', {'shell_id': shell, 'cols': cols + 37, 'rows': rows - 5}));
    await settle(14);
    expect(term.viewWidth, cols + 37);
    await compare('widened');

    await tester.runAsync(() => client.call('shell.resize', {'shell_id': shell, 'cols': cols - 23, 'rows': rows}));
    await settle(14);
    expect(term.viewWidth, cols - 23);
    await compare('narrowed');

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => client.disconnect());
  }, skip: sock == null || shell == null);
}
