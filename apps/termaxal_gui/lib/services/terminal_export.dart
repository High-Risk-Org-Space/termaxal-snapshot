import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xterm/xterm.dart';

/// "Export window" debug snapshot of a terminal tab: what the emulator shows,
/// next to the exact bytes it was fed, so rendering bugs (wrapping, stale tmux
/// paint, size mismatches) can be compared against the source.
class TerminalExport {
  final String header;

  /// The current screen, one line per row (`viewHeight` lines), trailing
  /// blanks trimmed.
  final String screen;

  /// The raw output stream as readable text: control bytes escaped (`\e`, `\r`,
  /// `\xNN`), a real line break after each `\n`.
  final String sourceEscaped;

  /// The raw output stream, byte for byte (`cat` it into a terminal of the same
  /// size to replay it).
  final Uint8List sourceRaw;

  TerminalExport({
    required this.header,
    required this.screen,
    required this.sourceEscaped,
    required this.sourceRaw,
  });

  String get screenFile => '$header\n$screen\n';
  String get sourceFile => '$header\n$sourceEscaped\n';

  /// Builds the snapshot. [info] is extra `key: value` context (shell id, PTY size
  /// reported by the daemon, follow mode, font size ...).
  static TerminalExport capture({
    required Terminal terminal,
    required Uint8List source,
    required bool sourceTruncated,
    Map<String, Object?> info = const {},
  }) {
    final now = DateTime.now();
    final header = StringBuffer()
      ..writeln('# Termaxal window export ${now.toIso8601String()}')
      ..writeln('# grid: ${terminal.viewWidth} x ${terminal.viewHeight}')
      ..writeln('# alt screen: ${terminal.isUsingAltBuffer}')
      ..writeln('# cursor: col ${terminal.buffer.cursorX}, row ${terminal.buffer.cursorY}')
      ..writeln('# buffer lines (incl. scrollback): ${terminal.buffer.lines.length}');
    info.forEach((k, v) => header.writeln('# $k: $v'));
    header.writeln('# source: ${source.length} bytes${sourceTruncated ? ' (oldest output dropped)' : ''}');
    header.write('# ${'-' * 60}');

    return TerminalExport(
      header: header.toString(),
      screen: renderScreen(terminal),
      sourceEscaped: escapeSource(source),
      sourceRaw: source,
    );
  }

  /// The rows currently on screen (the last `viewHeight` buffer lines).
  static String renderScreen(Terminal terminal) {
    final lines = terminal.buffer.lines;
    final start = (lines.length - terminal.viewHeight).clamp(0, lines.length);
    final out = StringBuffer();
    for (var i = start; i < lines.length; i++) {
      out.write(lineText(lines[i]).trimRight());
      if (i < lines.length - 1) out.write('\n');
    }
    return out.toString();
  }

  /// A line as shown: erased/unwritten cells are blanks (xterm's getText drops
  /// them, which glued e.g. tmux status-bar halves together), and the second
  /// cell of a wide character is skipped.
  static String lineText(BufferLine line) {
    final out = StringBuffer();
    for (var i = 0; i < line.length; i++) {
      if (i > 0 && line.getWidth(i - 1) == 2) continue;
      final cp = line.getCodePoint(i);
      out.writeCharCode(cp == 0 ? 0x20 : cp);
    }
    return out.toString();
  }

  /// Escapes control characters so the stream is readable and diffable.
  static String escapeSource(Uint8List bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    final out = StringBuffer();
    for (final rune in text.runes) {
      switch (rune) {
        case 0x1b:
          out.write(r'\e');
        case 0x0d:
          out.write(r'\r');
        case 0x0a:
          out.write('\\n\n');
        case 0x09:
          out.write(r'\t');
        case 0x07:
          out.write(r'\a');
        case 0x08:
          out.write(r'\b');
        case 0x5c:
          out.write(r'\\');
        default:
          if (rune < 0x20 || rune == 0x7f) {
            out.write('\\x${rune.toRadixString(16).padLeft(2, '0')}');
          } else {
            out.writeCharCode(rune);
          }
      }
    }
    return out.toString();
  }

  /// Writes `<base>-window.txt`, `<base>-source.txt` and `<base>-source.raw` into
  /// [dir] and returns their paths.
  Future<List<String>> writeTo(Directory dir, String base) async {
    await dir.create(recursive: true);
    final sep = Platform.pathSeparator;
    final window = File('${dir.path}$sep$base-window.txt');
    final escaped = File('${dir.path}$sep$base-source.txt');
    final raw = File('${dir.path}$sep$base-source.raw');
    await window.writeAsString(screenFile);
    await escaped.writeAsString(sourceFile);
    await raw.writeAsBytes(sourceRaw);
    return [window.path, escaped.path, raw.path];
  }

  /// Where exports are saved: ~/termaxal-exports on desktop, the app's temp
  /// directory elsewhere (Android has no shared home; use the copy buttons there).
  static Directory defaultDir() {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty && (Platform.isLinux || Platform.isMacOS || Platform.isWindows)) {
      return Directory('$home${Platform.pathSeparator}termaxal-exports');
    }
    return Directory('${Directory.systemTemp.path}${Platform.pathSeparator}termaxal-exports');
  }
}
