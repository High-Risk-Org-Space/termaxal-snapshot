import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/tmux_fill.dart';

/// A [cols]x[rows] client showing a [w]x[h] tmux window, as tmux 3.6 draws it.
List<String> client(int cols, int rows, int w, int h, {List<String> status = const ['[work] 0:top*'], bool top = false}) {
  final win = [for (var r = 0; r < h; r++) 'row $r of the window'.padRight(w).substring(0, w)];
  final out = <String>[];
  for (final l in win) {
    out.add(w < cols ? '$l│${'·' * (cols - w - 1)}' : l);
  }
  if (h < rows - status.length) {
    out.add(w < cols ? '${'─' * w}┘${'·' * (cols - w - 1)}' : '─' * w);
    while (out.length < rows - status.length) {
      out.add('·' * cols);
    }
  }
  final st = [for (final s in status) s.padRight(cols)];
  return top ? [...st, ...out] : [...out, ...st];
}

void main() {
  test('narrower and shorter window', () {
    expect(tmuxFitSize(client(90, 30, 60, 14)), (cols: 60, rows: 15));
  });

  test('narrower only', () {
    expect(tmuxFitSize(client(90, 15, 60, 14)), (cols: 60, rows: 15));
  });

  test('shorter only', () {
    expect(tmuxFitSize(client(60, 25, 60, 14)), (cols: 60, rows: 15));
  });

  test('status line at the top, and two status lines', () {
    expect(tmuxFitSize(client(80, 25, 60, 14, top: true)), (cols: 60, rows: 15));
    expect(tmuxFitSize(client(80, 25, 60, 13, top: true, status: ['[work] 0:top*', 'P: 0'])), (cols: 60, rows: 15));
    expect(tmuxFitSize(client(60, 25, 60, 13, top: true, status: ['[work] 0:top*', 'P: 0'])), (cols: 60, rows: 15));
  });

  test('status line off', () {
    expect(tmuxFitSize(client(80, 25, 60, 14, status: [])), (cols: 60, rows: 14));
  });

  test('nothing to fit', () {
    expect(tmuxFitSize(client(60, 15, 60, 14)), isNull);
    expect(tmuxFitSize(['hello', 'world', '']), isNull);
  });

  test('ordinary rules and pane borders are not fill', () {
    // A full-width rule (tmux pane split) with content under it.
    expect(tmuxFitSize(['top pane', '─' * 40, 'bottom pane', '[s] 0:bash*']), isNull);
    // A vertical split: content on both sides.
    expect(tmuxFitSize([for (var i = 0; i < 5; i++) 'left     │right', '[s] 0:bash*']), isNull);
    // Dots after a bar in one row only, then other content.
    expect(
      tmuxFitSize(['a │....', 'b │ c', 'ccc', 'ddd', 'eee', 'fff', 'ggg', 'hhh']),
      isNull,
    );
  });

  test('wide characters keep columns aligned', () {
    final c = client(40, 10, 20, 5);
    c[0] = '🙂 x'.padRight(21) + c[0].substring(20); // 20 cells: the glyph is 2 UTF-16 units, 1 cell
    expect(tmuxFitSize(c), (cols: 20, rows: 6));
  });
}
