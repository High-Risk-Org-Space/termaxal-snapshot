import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:xterm/xterm.dart';
import 'connectivity_service.dart';
import 'ipc_channel.dart';
import 'ipc_client.dart';
import 'terminal_preferences_service.dart';

class TerminalStreamSession {
  final int shellId;
  final String host;
  final Terminal terminal;
  final void Function(String cwd)? onCwdChange;
  final void Function(String text)? onData;
  final void Function()? onDisconnect;

  /// The daemon resized the PTY (in-band notice, delivered before any output the
  /// resize causes). Lets a viewer resize its grid before tmux/vim repaint.
  void Function(int cols, int rows)? onSizeNotice;

  /// True while another terminal owns this shell (this tab only mirrors it): that
  /// terminal already answers device queries, so our automatic replies (DA, cursor
  /// position, colour reports) would reach the shell twice and show up as junk.
  bool Function()? isViewerOnly;

  /// Keyboard or mouse input from this view (not the emulator's automatic replies).
  void Function()? onUserInput;

  IpcChannel? _socket;
  bool _upgraded = false;
  bool _isClosed = false;
  final List<int> _headerBytes = [];

  // Output is decoded as one continuous UTF-8 stream: socket chunks can split a
  // multi-byte character (tmux borders, powerline glyphs), and decoding each
  // chunk on its own turns the halves into U+FFFD and shifts every later column.
  late final ByteConversionSink _utf8In = const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(StringConversionSink.fromStringSink(_ForwardingStringSink(_processTerminalOutput)));

  // Raw output bytes for "Export window" (newest kept, capped).
  static const int _sourceCap = 2 * 1024 * 1024;
  final List<Uint8List> _source = [];
  int _sourceLen = 0;
  bool _sourceTruncated = false;

  /// The exact bytes received from the shell since attach (incl. the replay),
  /// newest [_sourceCap] bytes.
  Uint8List get rawSource {
    final b = BytesBuilder(copy: false);
    for (final c in _source) {
      b.add(c);
    }
    return b.toBytes();
  }

  bool get rawSourceTruncated => _sourceTruncated;

  void _recordSource(List<int> bytes) {
    if (bytes.isEmpty) return;
    final chunk = Uint8List.fromList(bytes);
    _source.add(chunk);
    _sourceLen += chunk.length;
    while (_sourceLen > _sourceCap && _source.length > 1) {
      _sourceLen -= _source.removeAt(0).length;
      _sourceTruncated = true;
    }
  }

  void _feed(List<int> bytes) {
    _recordSource(bytes);
    _utf8In.add(bytes);
  }

  // Predictive speculative text input simulation queue (Mosh-style local echo for high latency)
  final List<String> _predictionQueue = [];

  bool _isTmuxDetected = false;

  int? _lastCols;
  int? _lastRows;
  Timer? _resizeDebounceTimer;

  TerminalStreamSession({
    required this.shellId,
    required this.host,
    required this.terminal,
    this.onCwdChange,
    this.onData,
    this.onDisconnect,
  });

  /// Records a size already pushed to the remote PTY so it isn't re-sent.
  void markSized(int cols, int rows) {
    _lastCols = cols;
    _lastRows = rows;
  }

  bool get isTmuxDetected => _isTmuxDetected;

  int? get lastCols => _lastCols;
  int? get lastRows => _lastRows;

  /// A debounced resize is queued but not yet sent.
  bool get resizeQueued => _resizeDebounceTimer?.isActive ?? false;

  /// Forgets the last size sent, so the next [resize] is pushed even if unchanged
  /// (another client may have resized the PTY in the meantime).
  void forgetSize() {
    _lastCols = null;
    _lastRows = null;
  }

  bool get isPredictiveEchoActive {
    // If running in alternate screen buffer or tmux detected,
    // NEVER speculatively echo characters locally - the application manages its own screen.
    if (terminal.isUsingAltBuffer || _isTmuxDetected) return false;

    final mode = TerminalPreferencesService.predictiveEchoMode;
    if (mode == PredictiveEchoMode.alwaysOn) return true;
    if (mode == PredictiveEchoMode.disabled) return false;
    // Auto: engage when latency is high (>= 80ms)
    return ConnectivityService.instance.isHighLatency;
  }

  bool _isPrintableText(String text) {
    if (text.isEmpty) return false;
    for (final rune in text.runes) {
      if (rune < 32 || rune == 127) return false;
    }
    return true;
  }

  Future<void> connect([String? socketPath]) async {
    final path = socketPath ?? TermaxalClient.defaultSocketPath();
    _socket = await IpcChannel.connect(path);

    // Send shell.stream JSON-RPC request line
    final req = '${jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'shell.stream',
      'params': {'shell_id': shellId, 'replay': true, 'size_events': true},
    })}\n';
    try {
      _socket?.write(req);
    } catch (_) {}

    // Hook user keyboard/mouse input to socket
    terminal.onOutput = (data) {
      if (_isClosed || _socket == null) return;
      final reply = isTerminalReply(data);
      if ((isViewerOnly?.call() ?? false) && reply) return;
      if (!reply && data != '\x1b[I' && data != '\x1b[O') onUserInput?.call(); // focus reports aren't input

      final bool simulate = isPredictiveEchoActive;

      // Handle bracketed paste: \x1b[200~<content>\x1b[201~
      if (data.startsWith('\x1b[200~') && data.endsWith('\x1b[201~')) {
        final content = data.substring(6, data.length - 6);
        if (simulate && _isPrintableText(content)) {
          // Speculatively write pasted text locally for instant 0-latency echo
          terminal.write(content);
          for (final ch in content.split('')) {
            _predictionQueue.add(ch);
          }
        }
        try {
          _socket?.write(data);
        } catch (_) {}
        return;
      }

      if (simulate && _isPrintableText(data)) {
        // Speculatively simulate printable text locally for real-time responsiveness
        terminal.write(data);
        for (final ch in data.split('')) {
          _predictionQueue.add(ch);
        }
        try {
          _socket?.write(data);
        } catch (_) {}
      } else if (simulate && (data == '\x7f' || data == '\b')) {
        // Speculatively backspace last predicted character
        if (_predictionQueue.isNotEmpty) {
          _predictionQueue.removeLast();
          terminal.write('\b \b');
        }
        try {
          _socket?.write(data);
        } catch (_) {}
      } else {
        // Navigation keys (arrows), hotkeys/control chars (Ctrl+C, etc.), Tab, Enter, Escape:
        // Clear prediction queue and send directly to remote socket without local simulation
        _predictionQueue.clear();
        try {
          _socket?.write(data);
        } catch (_) {}
      }
    };

    // Listen to data from server
    _socket!.stream.listen(
      (data) {
        if (!_upgraded) {
          // The JSON-RPC response line comes first; terminal bytes follow it.
          _headerBytes.addAll(data);
          final newlineIdx = _headerBytes.indexOf(0x0a);
          if (newlineIdx != -1) {
            _upgraded = true;
            final remaining = _headerBytes.sublist(newlineIdx + 1);
            _headerBytes.clear();
            if (remaining.isNotEmpty) _feed(remaining);
          }
        } else {
          _feed(data);
        }
      },
      onDone: () {
        close();
        onDisconnect?.call();
      },
      onError: (_) {
        close();
        onDisconnect?.call();
      },
    );
  }

  static const String _sizeNoticePrefix = '\x1b]7799;termaxal-size=';

  /// Automatic replies a terminal emulator sends to device queries (never typed).
  static final RegExp _replyPattern = RegExp(
    r'^(?:\x1b\[[?>=]?[\d;]*c'          // primary/secondary device attributes
    r'|\x1b\[\d+;\d+R'                  // cursor position report
    r'|\x1b\[\d*n'                       // device status report
    r'|\x1b\[\??[\d;]+\$y'             // mode report (DECRPM)
    r'|\x1b\][\d;]*;?rgb:[^\x07\x1b]*(?:\x07|\x1b\\)' // colour query replies
    r'|\x1bP[\s\S]*?\x1b\\'           // DCS replies (XTVERSION, DECRQSS ...)
    r')+$',
  );

  static bool isTerminalReply(String data) => data.isNotEmpty && _replyPattern.hasMatch(data);

  /// Splits out in-band size notices so each takes effect exactly between the
  /// output before and after it.
  void _processTerminalOutput(String text) {
    var rest = text;
    while (true) {
      final i = rest.indexOf(_sizeNoticePrefix);
      if (i < 0) break;
      final end = rest.indexOf('\x07', i);
      if (end < 0) break; // split across chunks: xterm ignores it, the poll catches up
      if (i > 0) _processChunk(rest.substring(0, i));
      final m = RegExp(r'^(\d+)x(\d+)$').firstMatch(rest.substring(i + _sizeNoticePrefix.length, end));
      if (m != null) {
        onSizeNotice?.call(int.parse(m.group(1)!), int.parse(m.group(2)!));
      }
      rest = rest.substring(end + 1);
    }
    if (rest.isNotEmpty) _processChunk(rest);
  }

  void _processChunk(String text) {
    // Check for OSC 7 sequence: \x1b]7;file://hostname/path\x07 or \x1b]7;file://hostname/path\x1b\
    final osc7 = RegExp(r'\x1b\]7;file://[^/]*([^\x07\x1b]+)(?:\x07|\x1b\\)');
    final match = osc7.firstMatch(text);
    if (match != null) {
      final cwd = match.group(1);
      if (cwd != null && cwd.isNotEmpty) {
        onCwdChange?.call(cwd);
      }
    }

    // Auto-detect tmux presence from terminal signatures / status bars
    if (!_isTmuxDetected) {
      if (text.contains('\x1b[18t') ||
          text.contains('\x1b[?2031h') ||
          text.contains('\x1b[?1049h') ||
          text.contains('window_bigger') ||
          // tmux status bar ("[session] 1:window"), ignoring SGR codes in between
          RegExp(r'\[[\w-]+\]\s+(?:\x1b\[[\d;]*m)*\d+:').hasMatch(text)) {
        _isTmuxDetected = true;
        _predictionQueue.clear();
      }
    }

    String toWrite = text;

    if (_predictionQueue.isNotEmpty) {
      // Reconcile speculative echo with authoritative server output
      var matchCount = 0;
      final runes = text.runes.toList();
      while (matchCount < runes.length && matchCount < _predictionQueue.length) {
        final expected = _predictionQueue[matchCount];
        final actual = String.fromCharCode(runes[matchCount]);
        if (expected == actual) {
          matchCount++;
        } else {
          break;
        }
      }

      if (matchCount > 0) {
        _predictionQueue.removeRange(0, matchCount);
        toWrite = String.fromCharCodes(runes.sublist(matchCount));
      }

      // If server sent carriage return, newline, or escape sequence, clear any stale predictions
      if (text.contains('\r') || text.contains('\n') || text.contains('\x1b')) {
        _predictionQueue.clear();
      }
    }

    if (toWrite.isNotEmpty) {
      terminal.write(toWrite);
      onData?.call(toWrite);
    }
  }

  void resize(int cols, int rows, TermaxalClient client, {bool immediate = false}) {
    if (_isClosed) return;
    if (_lastCols == cols && _lastRows == rows) return;

    // Send immediately if first resize or explicit immediate requested (prevents 80x24 initial tear)
    if (immediate || _lastCols == null || _lastRows == null) {
      _lastCols = cols;
      _lastRows = rows;
      _resizeDebounceTimer?.cancel();
      client.call('shell.resize', {
        'shell_id': shellId,
        'cols': cols,
        'rows': rows,
      }).catchError((_) => null);
      return;
    }

    // Debounce subsequent continuous window drag-resizes by 150ms
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = Timer(const Duration(milliseconds: 150), () {
      if (_isClosed) return;
      _lastCols = cols;
      _lastRows = rows;
      client.call('shell.resize', {
        'shell_id': shellId,
        'cols': cols,
        'rows': rows,
      }).catchError((_) => null);
    });
  }

  void sendInput(String text) {
    if (!_isClosed && _socket != null) {
      if (isPredictiveEchoActive && _isPrintableText(text)) {
        terminal.write(text);
        for (final ch in text.split('')) {
          _predictionQueue.add(ch);
        }
      } else {
        _predictionQueue.clear();
      }
      try {
        _socket?.write(text);
      } catch (_) {}
    }
  }

  void close() {
    _isClosed = true;
    _resizeDebounceTimer?.cancel();
    _predictionQueue.clear();
    try {
      _socket?.destroy();
    } catch (_) {}
    _socket = null;
  }
}

/// Forwards each decoded piece of a chunked conversion as it arrives.
class _ForwardingStringSink implements StringSink {
  final void Function(String) onChunk;
  _ForwardingStringSink(this.onChunk);

  @override
  void write(Object? obj) {
    final str = '$obj';
    if (str.isNotEmpty) onChunk(str);
  }

  @override
  void writeCharCode(int charCode) => onChunk(String.fromCharCode(charCode));

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) => write(objects.join(separator));

  @override
  void writeln([Object? obj = '']) => write('$obj\n');
}
