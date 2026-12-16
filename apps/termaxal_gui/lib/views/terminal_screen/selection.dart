part of '../terminal_screen.dart';

String _getFormattedSelectionText(Terminal terminal, BufferRange selection) {
  final range = selection.normalized;
  final builder = StringBuffer();
  final buffer = terminal.buffer;

  for (var segment in range.toSegments()) {
    if (segment.line < 0 || segment.line >= buffer.lines.length) {
      continue;
    }
    final line = buffer.lines[segment.line];
    if (!(segment.line == range.begin.y ||
        segment.line == 0 ||
        line.isWrapped)) {
      builder.write('\n');
    }

    final lineBuf = StringBuffer();
    final int from = (segment.start ?? 0).clamp(0, line.length);
    final int to = (segment.end ?? line.length).clamp(0, line.length);
    for (var i = from; i < to; i++) {
      final codePoint = line.getCodePoint(i);
      final width = line.getWidth(i);
      if (codePoint != 0 && i + width <= to) {
        lineBuf.writeCharCode(codePoint);
        if (width == 2) i++;
      } else {
        lineBuf.write(' ');
      }
    }
    final lineStr = lineBuf.toString();
    builder.write(line.isWrapped ? lineStr : lineStr.replaceFirst(RegExp(r'\s+$'), ''));
  }

  return builder.toString();
}

void _selectAll(TerminalTab tab) {
  final buffer = tab.terminal.buffer;
  tab.terminalController.setSelection(
    buffer.createAnchor(0, 0),
    buffer.createAnchor(tab.terminal.viewWidth, buffer.lines.length - 1),
    mode: SelectionMode.line,
  );
}

/// A selection was made with the mouse: remember it for middle-click paste and
/// copy it right away when "Copy on Select" is on.
void _onSelectionFinished(TerminalTab tab) {
  final sel = tab.terminalController.selection;
  if (sel == null) return;
  final text = _getFormattedSelectionText(tab.terminal, sel);
  if (text.isEmpty) return;
  tab.lastSelection = text;
  if (TerminalPreferencesService.copyOnSelect) Clipboard.setData(ClipboardData(text: text));
}
