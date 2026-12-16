import 'package:xterm/xterm.dart';

/// When a tmux session is attached from several terminals, tmux draws its window
/// at one size and, in every client larger than that, fills the rest with dots
/// behind a border, keeping the status line at the client's own edge:
///
/// ```
/// top - 08:44 ...         │·········
///  PID USER ...           │·········
/// ────────────────────────┘·········
/// ··································
/// [work] 0:top*         "host" 08:44
/// ```
///
/// [tmuxFitSize] reads that from the screen and returns the client size at which
/// tmux would draw the window with nothing left over (window plus status lines),
/// or null if the screen shows no such fill.
({int cols, int rows})? tmuxFitSize(List<String> screen) {
  // One entry per cell (code points, so astral characters don't shift columns).
  final cells = [for (final l in screen) l.runes.toList()];
  final rows = cells.length;
  if (rows < 3) return null;
  final cols = cells.fold<int>(0, (m, l) => l.length > m ? l.length : m);
  if (cols < 3) return null;
  for (final l in cells) {
    while (l.length < cols) {
      l.add(0x20); // erased cells are blanks
    }
  }

  const dot = 0xB7, period = 0x2E, vBar = 0x2502, hBar = 0x2500, corner = 0x2518; // · . │ ─ ┘
  bool fillFrom(List<int> line, int start) {
    for (var i = start; i < line.length; i++) {
      if (line[i] != dot && line[i] != period) return false;
    }
    return true;
  }

  // Right fill: rows with "│" at the window's width and only fill after it. They
  // must form one block: the window's rows.
  int? width, firstSide, lastSide;
  for (var r = 0; r < rows; r++) {
    final line = cells[r];
    final w = line.lastIndexOf(vBar);
    if (w <= 0 || w >= cols - 1 || !fillFrom(line, w + 1)) continue;
    if (width != null && w != width) return null;
    if (lastSide != null && lastSide != r - 1) return null;
    width = w;
    firstSide ??= r;
    lastSide = r;
  }
  final w = width ?? cols;

  // Bottom fill: a border of "─" as wide as the window (then "┘" and fill when the
  // window is narrower too), then rows of fill only.
  int? border;
  var fillRows = 0;
  for (var r = 0; r < rows - 1 && border == null; r++) {
    final line = cells[r];
    if (line.take(w).any((c) => c != hBar)) continue;
    if (w < cols && (line[w] != corner || !fillFrom(line, w + 1))) continue;
    // Full width: only with fill below, else it may be a rule or a pane border.
    if (w == cols && !fillFrom(cells[r + 1], 0)) continue;
    border = r;
    for (var k = r + 1; k < rows && fillFrom(cells[k], 0); k++) {
      fillRows++;
    }
  }
  if (width == null && border == null) return null;
  // With both, the side block is the whole window and ends at the border.
  if (width != null && border != null && lastSide != border - 1) return null;

  // What is left is tmux's status lines (0-5, at the top or the bottom).
  final statusTop = firstSide ?? 0;
  final statusBottom = rows - (border != null ? border + 1 + fillRows : lastSide! + 1);
  if (statusTop + statusBottom > 5 || (statusTop > 0 && statusBottom > 0)) return null;

  final fit = (cols: w, rows: rows - (border != null ? 1 + fillRows : 0));
  return fit.cols == cols && fit.rows == rows ? null : fit;
}

/// [tmuxFitSize] for what [terminal] shows (alternate screen only: tmux runs there).
({int cols, int rows})? tmuxFitSizeOf(Terminal terminal) {
  if (!terminal.isUsingAltBuffer) return null;
  final lines = terminal.buffer.lines;
  final start = (lines.length - terminal.viewHeight).clamp(0, lines.length);
  return tmuxFitSize([
    for (var i = start; i < lines.length; i++)
      String.fromCharCodes([
        for (var c = 0; c < lines[i].length; c++) lines[i].getCodePoint(c) == 0 ? 0x20 : lines[i].getCodePoint(c),
      ]),
  ]);
}
