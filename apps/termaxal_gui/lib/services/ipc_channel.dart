import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A raw byte connection to termaxald.
///
/// * Linux / macOS: the daemon's Unix-domain socket, opened directly.
/// * Windows: the daemon listens on a named pipe, which `dart:io` cannot open.
///   We run the bundled CLI as `termaxal daemon bridge`, which connects to the
///   pipe (starting the daemon if needed) and relays it over stdin/stdout.
///   Dart starts it with CREATE_NO_WINDOW, so no console window appears.
abstract class IpcChannel {
  /// Bytes from the daemon. Single-subscription.
  Stream<Uint8List> get stream;

  /// Send UTF-8 text.
  void write(String text);

  /// Send raw bytes.
  void add(List<int> bytes);

  Future<void> close();

  void destroy();

  /// [socketPath]: Unix socket path, or on Windows an optional pipe name
  /// override (null/empty = the daemon's default per-user pipe).
  static Future<IpcChannel> connect(String? socketPath) {
    if (Platform.isWindows) return _BridgeChannel.start(socketPath);
    if (socketPath == null || socketPath.isEmpty) {
      throw ArgumentError('socket path required on this platform');
    }
    return _SocketChannel.connect(socketPath);
  }

  /// The bundled `termaxal` CLI: next to the GUI executable (Windows zip,
  /// Linux AppImage, macOS Contents/MacOS), else on PATH.
  static Future<String?> locateCli() async {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final name = Platform.isWindows ? 'termaxal.exe' : 'termaxal';
    final local = File('$exeDir${Platform.pathSeparator}$name');
    if (local.existsSync()) return local.path;
    try {
      final check = await Process.run(Platform.isWindows ? 'where' : 'which', [name]);
      final out = check.stdout.toString().trim();
      if (check.exitCode == 0 && out.isNotEmpty) {
        return out.split(RegExp(r'\r?\n')).first.trim();
      }
    } catch (_) {}
    return null;
  }
}

class _SocketChannel implements IpcChannel {
  final Socket _socket;
  _SocketChannel(this._socket);

  static Future<_SocketChannel> connect(String path) async {
    final address = InternetAddress(path, type: InternetAddressType.unix);
    return _SocketChannel(await Socket.connect(address, 0));
  }

  @override
  Stream<Uint8List> get stream => _socket;

  @override
  void write(String text) => _socket.write(text);

  @override
  void add(List<int> bytes) => _socket.add(bytes);

  @override
  Future<void> close() => _socket.close();

  @override
  void destroy() => _socket.destroy();
}

class _BridgeChannel implements IpcChannel {
  static const _readyLine = 'TERMAXAL-BRIDGE-READY';

  final Process _process;
  @override
  final Stream<Uint8List> stream;

  _BridgeChannel(this._process, this.stream) {
    // Writes after the bridge exits surface here; the stream's onDone already
    // reports the disconnect, so don't let them become unhandled errors.
    _process.stdin.done.catchError((_) {});
  }

  static Future<_BridgeChannel> start(String? pipeOverride) async {
    final exe = await IpcChannel.locateCli();
    if (exe == null) {
      throw const SocketException(
          'termaxal.exe not found next to the app or on PATH (needed to reach the daemon pipe)');
    }
    final args = <String>[
      if (pipeOverride != null && pipeOverride.isNotEmpty) ...['--socket', pipeOverride],
      'daemon',
      'bridge',
    ];
    final process = await Process.start(exe, args);

    final out = StreamController<Uint8List>();
    final ready = Completer<void>();
    final pending = <int>[];
    final stderrText = StringBuffer();
    process.stderr.transform(utf8.decoder).listen(stderrText.write, onError: (_) {});

    process.stdout.listen(
      (chunk) {
        if (ready.isCompleted) {
          out.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
          return;
        }
        pending.addAll(chunk);
        final nl = pending.indexOf(10);
        if (nl < 0) return;
        final line = utf8.decode(pending.sublist(0, nl), allowMalformed: true).trim();
        final rest = pending.sublist(nl + 1);
        pending.clear();
        if (line == _readyLine) {
          ready.complete();
          if (rest.isNotEmpty) out.add(Uint8List.fromList(rest));
        } else {
          ready.completeError(SocketException('unexpected bridge output: $line'));
        }
      },
      onError: (Object e) {
        if (!ready.isCompleted) ready.completeError(e);
        out.addError(e);
      },
      onDone: () {
        if (!ready.isCompleted) {
          final msg = stderrText.toString().trim();
          ready.completeError(SocketException(
              msg.isEmpty ? 'termaxal bridge exited before connecting' : msg));
        }
        out.close();
      },
    );

    try {
      await ready.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      process.kill();
      rethrow;
    }
    return _BridgeChannel(process, out.stream);
  }

  @override
  void write(String text) => add(utf8.encode(text));

  @override
  void add(List<int> bytes) {
    try {
      _process.stdin.add(bytes);
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    try {
      await _process.stdin.close();
    } catch (_) {}
    _process.kill();
  }

  @override
  void destroy() => _process.kill();
}
