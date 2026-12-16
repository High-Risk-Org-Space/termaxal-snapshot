import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import '../models/models.dart';
import 'ipc_channel.dart';

typedef _EmbeddedStartNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> socketPath,
  ffi.Pointer<ffi.Uint8> homeDir,
);
typedef _EmbeddedStartDart = int Function(
  ffi.Pointer<ffi.Uint8> socketPath,
  ffi.Pointer<ffi.Uint8> homeDir,
);
typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8> ptr);

class RpcException implements Exception {
  static const int hostKeyUnknownCode = -32010;
  static const int hostKeyChangedCode = -32011;
  static const int authFailedCode = -32012;
  static const int passphraseRequiredCode = -32020;
  static const int vpnDisconnectedCode = -32021;

  final int code;
  final String message;
  final dynamic data;

  RpcException(this.code, this.message, [this.data]);

  bool get isHostKeyUnknown => code == hostKeyUnknownCode;
  bool get isHostKeyChanged => code == hostKeyChangedCode;
  bool get isAuthFailed => code == authFailedCode;
  bool get isPassphraseRequired => code == passphraseRequiredCode;
  bool get isVpnDisconnected => code == vpnDisconnectedCode;

  bool get serverAcceptsPassword {
    if (data is! Map) return false;
    final methods = (data as Map)['methods'];
    if (methods is! List) return false;
    for (final m in methods) {
      final s = m.toString().toLowerCase();
      if (s.contains('password') || s.contains('keyboard')) {
        return true;
      }
    }
    return false;
  }

  @override
  String toString() => 'RpcException($code): $message';
}

/// The running daemon doesn't know an IPC method: it is older than this app.
class DaemonTooOldException implements Exception {
  DaemonTooOldException(this.method);
  final String method;

  @override
  String toString() => 'The Termaxal daemon running now is older than this app and lacks "$method". '
      'Restart the daemon (the banner offers it, or run `termaxal daemon stop`) and try again.';
}

class TermaxalClient {
  IpcChannel? _socket;
  final Map<int, Completer<dynamic>> _pending = {};
  int _nextId = 1;
  String _buffer = '';
  bool _isConnected = false;

  /// Endpoint [_socket] is connected to, and the in-flight [connect] call.
  /// Startup fires several RPCs at once (main screen, vault, terminal, ...)
  /// and each one auto-connects when the client is not connected yet; without
  /// sharing one attempt they disconnect each other's socket mid-handshake
  /// and the losers fail with "Connection closed".
  String? _connectedPath;
  Future<void>? _connecting;

  bool get isConnected => _isConnected;

  /// Unix socket path. On Windows: the `TERMAXAL_SOCKET` pipe override, or ''
  /// meaning the daemon's default per-user pipe (resolved by the CLI bridge,
  /// since the name embeds the user's SID).
  static String defaultSocketPath() {
    if (Platform.isWindows) {
      return Platform.environment['TERMAXAL_SOCKET'] ?? '';
    }
    final env = Platform.environment['TERMAXAL_SOCKET'];
    if (env != null && env.isNotEmpty) return env;
    if (Platform.isAndroid) {
      return '${Directory.systemTemp.path}/termaxal/termaxald.sock';
    }
    return resolveDesktopSocketPath(
      environment: Platform.environment,
      uid: _currentUid(),
      tempDir: Directory.systemTemp.path,
      dirOwnerUid: _dirOwnerUid,
    );
  }

  /// Pure resolver mirroring `crates/termaxal-core/src/paths.rs`:
  /// `TERMAXAL_SOCKET` > `$TERMAXAL_RUNTIME_DIR` > `$XDG_RUNTIME_DIR/termaxal`
  /// > `$TMPDIR/termaxal-<uid>`. The exact path is returned even when the
  /// socket does not exist yet. If the parent directory exists it must be
  /// owned by [uid]; otherwise a [StateError] is thrown (no fallback).
  /// [dirOwnerUid] returns the owner uid of an existing directory, or null if
  /// the directory does not exist.
  static String resolveDesktopSocketPath({
    required Map<String, String> environment,
    required int uid,
    required String tempDir,
    required int? Function(String dir) dirOwnerUid,
  }) {
    String? nonEmpty(String k) {
      final v = environment[k];
      return (v == null || v.isEmpty) ? null : v;
    }

    final explicit = nonEmpty('TERMAXAL_SOCKET');
    if (explicit != null) return explicit;

    final String dir;
    final runtime = nonEmpty('TERMAXAL_RUNTIME_DIR');
    final xdg = nonEmpty('XDG_RUNTIME_DIR');
    if (runtime != null) {
      dir = runtime;
    } else if (xdg != null) {
      dir = '$xdg/termaxal';
    } else {
      dir = '$tempDir/termaxal-$uid';
    }

    final owner = dirOwnerUid(dir);
    if (owner != null && owner != uid) {
      throw StateError('Refusing to use $dir for the Termaxal socket: it is '
          'owned by uid $owner, not the current user (uid $uid).');
    }
    return '$dir/termaxald.sock';
  }

  static int _currentUid() {
    try {
      final libc = ffi.DynamicLibrary.process();
      return libc.lookupFunction<ffi.Uint32 Function(), int Function()>('geteuid')();
    } catch (_) {
      final r = Process.runSync('id', ['-u']);
      return int.parse((r.stdout as String).trim());
    }
  }

  static int? _dirOwnerUid(String dir) {
    if (FileSystemEntity.typeSync(dir, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return null;
    }
    final args = Platform.isMacOS ? ['-f', '%u', dir] : ['-c', '%u', dir];
    final r = Process.runSync('stat', args);
    final uid = r.exitCode == 0 ? int.tryParse((r.stdout as String).trim()) : null;
    if (uid == null) {
      throw StateError('Cannot determine owner of $dir: ${r.stderr}');
    }
    return uid;
  }

  /// Human-readable daemon endpoint for diagnostics.
  static String describeSocketPath() {
    final p = defaultSocketPath();
    if (Platform.isWindows && p.isEmpty) {
      return r'\\.\pipe\termaxald-<your SID> (named pipe, via termaxal.exe bridge)';
    }
    return p;
  }

  /// Daemon log file path computed client-side to mirror
  /// `termaxal_core::paths::log_path()`.
  static String defaultLogPath({
    Map<String, String>? environment,
    bool? isWindows,
    bool? isAndroid,
    String? tempDirPath,
  }) {
    final env = environment ?? Platform.environment;
    final win = isWindows ?? Platform.isWindows;
    final android = isAndroid ?? Platform.isAndroid;
    final sep = win ? r'\' : '/';

    String trimTrailing(String p) => p.replaceAll(RegExp(r'[/\\]+$'), '');

    if (win) {
      final localAppData = env['LOCALAPPDATA']?.trim() ?? '';
      if (localAppData.isNotEmpty) {
        return '${trimTrailing(localAppData)}\\Termaxal\\termaxald.log';
      }
    }

    final xdgState = env['XDG_STATE_HOME']?.trim() ?? '';
    if (xdgState.isNotEmpty) {
      return '${trimTrailing(xdgState)}${sep}termaxal${sep}termaxald.log';
    }

    if (android) {
      final tmp = tempDirPath ?? Directory.systemTemp.path;
      final cacheParent = Directory(tmp).parent.path;
      return '${trimTrailing(cacheParent)}/files/.local/state/termaxal/termaxald.log';
    }

    final termaxalHome = env['TERMAXAL_HOME']?.trim() ?? '';
    final osHome = (win ? env['USERPROFILE'] : env['HOME'])?.trim() ?? '';
    final home = termaxalHome.isNotEmpty ? termaxalHome : osHome;
    if (home.isNotEmpty) {
      return '${trimTrailing(home)}$sep.local${sep}state${sep}termaxal${sep}termaxald.log';
    }

    final tmp = trimTrailing(tempDirPath ?? Directory.systemTemp.path);
    return '$tmp${sep}termaxal${sep}termaxald.log';
  }

  static bool _startEmbeddedAndroidDaemon() {
    try {
      final socketPath = defaultSocketPath();
      final cacheParent = Directory(Directory.systemTemp.path).parent;
      final homeDir = '${cacheParent.path}/files';
      Directory(homeDir).createSync(recursive: true);

      final libc = ffi.DynamicLibrary.process();
      final malloc = libc.lookupFunction<_MallocNative, _MallocDart>('malloc');
      final free = libc.lookupFunction<_FreeNative, _FreeDart>('free');

      ffi.Pointer<ffi.Uint8> toCString(String s) {
        final bytes = utf8.encode(s);
        final ptr = malloc(bytes.length + 1);
        for (int i = 0; i < bytes.length; i++) {
          ptr[i] = bytes[i];
        }
        ptr[bytes.length] = 0;
        return ptr;
      }

      final lib = ffi.DynamicLibrary.open('libtermaxal_core.so');
      final startFn = lib.lookupFunction<_EmbeddedStartNative, _EmbeddedStartDart>(
        'termaxal_embedded_daemon_start',
      );
      final sockPtr = toCString(socketPath);
      final homePtr = toCString(homeDir);
      try {
        final rc = startFn(sockPtr, homePtr);
        return rc == 0;
      } finally {
        free(sockPtr);
        free(homePtr);
      }
    } catch (_) {
      return false;
    }
  }

  static Future<bool> spawnDaemonIfAvailable() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return false;
    }
    if (Platform.isAndroid) {
      return _startEmbeddedAndroidDaemon();
    }
    if (!Platform.isLinux && !Platform.isMacOS && !Platform.isWindows) {
      return false;
    }

    try {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final binaryNames = Platform.isWindows
          ? ['termaxald.exe', 'termaxal.exe']
          : ['termaxald', 'termaxal'];

      String? targetPath;
      List<String> spawnArgs = [];

      // 1. Check in the same directory as the GUI executable
      for (final name in binaryNames) {
        final f = File('${exeDir.path}${Platform.pathSeparator}$name');
        if (f.existsSync()) {
          targetPath = f.path;
          if (name.startsWith('termaxal') && !name.contains('termaxald')) {
            spawnArgs = ['daemon', 'run'];
          }
          break;
        }
      }

      // 2. On macOS, check inside Contents/MacOS/
      if (targetPath == null && Platform.isMacOS) {
        final appDir = exeDir.path;
        for (final name in binaryNames) {
          final f = File('$appDir/$name');
          if (f.existsSync()) {
            targetPath = f.path;
            if (name == 'termaxal') spawnArgs = ['daemon', 'run'];
            break;
          }
        }
      }

      // 3. Fallback to system PATH
      if (targetPath == null) {
        for (final name in binaryNames) {
          try {
            final check = await Process.run(
              Platform.isWindows ? 'where' : 'which',
              [name],
            );
            if (check.exitCode == 0 && check.stdout.toString().trim().isNotEmpty) {
              targetPath = check.stdout.toString().trim().split('\n').first.trim();
              if (name == 'termaxal') spawnArgs = ['daemon', 'run'];
              break;
            }
          } catch (_) {}
        }
      }

      if (targetPath != null) {
        await Process.start(
          targetPath,
          spawnArgs,
          mode: ProcessStartMode.detached,
        );
        return true;
      }
    } catch (_) {}

    return false;
  }

  /// Connects to the daemon, sharing one attempt between concurrent
  /// callers and doing nothing when already connected to the same endpoint.
  /// Call [disconnect] first to force a fresh connection (daemon restart).
  Future<void> connect([String? path]) {
    final socketPath = path ?? defaultSocketPath();
    if (_isConnected && _socket != null && _connectedPath == socketPath) {
      return Future.value();
    }
    final inFlight = _connecting;
    if (inFlight != null) return inFlight;
    final attempt = _connect(socketPath);
    _connecting = attempt;
    return attempt.whenComplete(() {
      if (identical(_connecting, attempt)) _connecting = null;
    });
  }

  Future<void> _connect(String socketPath) async {
    await disconnect();

    if (Platform.isAndroid && !File(socketPath).existsSync()) {
      await spawnDaemonIfAvailable();
    }

    try {
      _socket = await IpcChannel.connect(socketPath);
    } catch (_) {
      // The Windows bridge already auto-starts the daemon; nothing to retry.
      if (Platform.isWindows) rethrow;
      // If daemon is not running, auto-spawn bundled or system daemon on desktop
      final spawned = await spawnDaemonIfAvailable();
      if (spawned) {
        // Poll for socket up to 3 seconds
        for (int i = 0; i < 30; i++) {
          await Future.delayed(const Duration(milliseconds: 100));
          try {
            _socket = await IpcChannel.connect(socketPath);
            break;
          } catch (_) {}
        }
      }
      if (_socket == null) {
        rethrow;
      }
    }
    _isConnected = true;
    _connectedPath = socketPath;

    // Chunked decoder: a multi-byte UTF-8 character may straddle two reads.
    final socket = _socket!;
    socket.stream.cast<List<int>>().transform(utf8.decoder).listen(
      (data) {
        _buffer += data;
        while (_buffer.contains('\n')) {
          final idx = _buffer.indexOf('\n');
          final line = _buffer.substring(0, idx).trim();
          _buffer = _buffer.substring(idx + 1);
          if (line.isNotEmpty) {
            _handleResponse(line);
          }
        }
      },
      onError: (err) {
        // A replaced socket closing late must not tear down its successor.
        if (identical(_socket, socket)) disconnect();
      },
      onDone: () {
        if (identical(_socket, socket)) disconnect();
      },
    );
  }

  Future<void> disconnect() async {
    _isConnected = false;
    _connectedPath = null;
    _buffer = '';
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(RpcException(-1, 'Connection closed'));
      }
    }
    _pending.clear();
    try {
      await _socket?.close();
    } catch (_) {
      try {
        _socket?.destroy();
      } catch (_) {}
    }
    _socket = null;
  }

  void _handleResponse(String line) {
    try {
      final map = jsonDecode(line) as Map<String, dynamic>;
      final id = map['id'] as int?;
      if (id != null && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        if (map.containsKey('error') && map['error'] != null) {
          final err = map['error'] as Map<String, dynamic>;
          completer.completeError(
            RpcException(
              err['code'] as int? ?? -32603,
              err['message'] as String? ?? 'RPC error',
              err['data'],
            ),
          );
        } else {
          completer.complete(map['result']);
        }
      }
    } catch (e) {
      // ignore parse error on malformed line
    }
  }

  Future<dynamic> call(String method, [dynamic params, Duration timeout = const Duration(seconds: 15)]) async {
    if (!_isConnected || _socket == null) {
      await connect();
    }
    final id = _nextId++;
    final completer = Completer<dynamic>();
    _pending[id] = completer;

    final req = {
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params ?? {},
    };

    final payload = '${jsonEncode(req)}\n';
    try {
      _socket?.write(payload);
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw RpcException(-32000, 'RPC request timed out for $method');
      },
    );
  }

  Future<DaemonStatus> getStatus() async {
    final res = await call('daemon.status');
    return DaemonStatus.fromJson(res as Map<String, dynamic>);
  }

  /// Asks the daemon to exit (its shells end with it).
  Future<void> shutdownDaemon() async {
    await call('daemon.shutdown');
  }

  Future<List<TunnelInfo>> listTunnels() async {
    final res = await call('tunnel.list');
    final map = res as Map<String, dynamic>;
    final list = (map['tunnels'] as List<dynamic>?) ?? [];
    return list.map((e) => TunnelInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> tunnelDown(int id) async {
    await call('tunnel.down', {'id': id});
  }

  Future<Map<String, dynamic>> tunnelUp({
    required String host,
    required String kind,
    String remoteHost = 'localhost',
    int remotePort = 0,
    int? localPort,
    String bind = '127.0.0.1',
    bool persist = true,
    String? identity,
    String? trustHostKey,
    String? keyPassphrase,
  }) async {
    final params = <String, dynamic>{
      'host': host,
      'kind': kind,
      'remote_host': remoteHost,
      'remote_port': remotePort,
      'bind': bind,
      'persist': persist,
    };
    if (localPort != null) {
      params['local_port'] = localPort;
    }
    if (identity != null) {
      params['identity'] = identity;
    }
    if (trustHostKey != null) {
      params['trust_host_key'] = trustHostKey;
    }
    if (keyPassphrase != null) {
      params['key_passphrase'] = keyPassphrase;
    }
    final res = await call('tunnel.up', params);
    return res as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> createTunnel({
    required String host,
    required int remotePort,
    int? localPort,
    String remoteHost = 'localhost',
    bool strictPort = false,
  }) async {
    return tunnelUp(
      host: host,
      kind: 'local',
      remoteHost: remoteHost,
      remotePort: remotePort,
      localPort: localPort,
    );
  }

  Future<List<ShellInfo>> listShells() async {
    final res = await call('shell.list');
    final map = res as Map<String, dynamic>;
    final list = (map['shells'] as List<dynamic>?) ?? [];
    return list.map((e) => ShellInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Actively probes why a connection to [host] fails (DNS, TCP, banner, host key,
  /// per-username authentication) and returns findings + a root-cause verdict.
  Future<Map<String, dynamic>> diagnoseConnect({
    required String host,
    int? port,
    String? user,
  }) async {
    final params = <String, dynamic>{'host': host};
    if (port != null) params['port'] = port;
    if (user != null) params['user'] = user;
    final res = await call('diagnose.connect', params);
    return Map<String, dynamic>.from(res as Map);
  }

  Future<Map<String, dynamic>> openShell({
    required String host,
    int cols = 80,
    int rows = 24,
    String? command,
    String? identity,
    String? trustHostKey,
    String? keyPassphrase,
  }) async {
    final params = <String, dynamic>{
      'host': host,
      'cols': cols,
      'rows': rows,
    };
    if (command != null) {
      params['command'] = command;
    }
    if (identity != null) {
      params['identity'] = identity;
    }
    if (trustHostKey != null) {
      params['trust_host_key'] = trustHostKey;
    }
    if (keyPassphrase != null) {
      params['key_passphrase'] = keyPassphrase;
    }
    final res = await call('shell.open', params);
    return res as Map<String, dynamic>;
  }

  /// The live plain local shell to reuse instead of spawning another one: prefer a
  /// shell a physical terminal is attached to, then the oldest. Null when none exist.
  Future<ShellInfo?> findLocalShell() async {
    final local = (await listShells())
        .where((s) => s.host == 'local' && s.alive && (s.command == null || s.command!.isEmpty))
        .toList()
      ..sort((a, b) {
        final attached = (b.attachedClients > 0 ? 1 : 0) - (a.attachedClients > 0 ? 1 : 0);
        return attached != 0 ? attached : a.id.compareTo(b.id);
      });
    return local.isEmpty ? null : local.first;
  }

  /// Attaches to the existing local shell if there is one, otherwise opens a new one.
  /// Returns the shell id.
  Future<int> reuseOrOpenLocalShell({int cols = 80, int rows = 24}) async {
    final existing = await findLocalShell();
    if (existing != null) return existing.id;
    final res = await openLocalShell(cols: cols, rows: rows);
    return res['shell_id'] as int? ?? 0;
  }

  Future<Map<String, dynamic>> openLocalShell({
    int cols = 80,
    int rows = 24,
    String? command,
  }) async {
    return openShell(
      host: 'local',
      cols: cols,
      rows: rows,
      command: command,
    );
  }

  Future<Map<String, dynamic>> createHandoff({
    required String host,
    String? command,
    String? cwd,
    int? shellId,
    List<Map<String, dynamic>> activeTunnels = const [],
  }) async {
    final params = <String, dynamic>{
      'host': host,
      'active_tunnels': activeTunnels,
    };
    if (command != null) params['command'] = command;
    if (cwd != null) params['cwd'] = cwd;
    if (shellId != null) params['shell_id'] = shellId;

    final res = await call('handoff.create', params);
    return res as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> resolveHandoff(String tokenOrUri) async {
    final res = await call('handoff.resolve', {
      'token': tokenOrUri,
    });
    return res as Map<String, dynamic>;
  }

  Future<void> killShell(int shellId) async {
    await call('shell.kill', {'shell_id': shellId});
  }

  Future<List<SftpEntry>> sftpList({
    required String host,
    required String path,
  }) async {
    final res = await call('sftp.list', {
      'host': host,
      'path': path,
    });
    final map = res as Map<String, dynamic>;
    final entries = (map['entries'] as List<dynamic>?) ?? [];
    return entries.map((e) => SftpEntry.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Like [sftpList], with the directory as the server resolved it (e.g. the
  /// home directory for ".").
  Future<DirListing> sftpListing({required String host, required String path}) async {
    final map = await call('sftp.list', {'host': host, 'path': path}) as Map<String, dynamic>;
    final entries = (map['entries'] as List<dynamic>?) ?? [];
    return DirListing(
      map['canonical_path'] as String? ?? path,
      entries.map((e) => SftpEntry.fromJson(e as Map<String, dynamic>)).toList(),
    );
  }

  Future<({List<int> data, bool eof})> sftpRead({
    required String host,
    required String path,
    int offset = 0,
    int length = 64 * 1024,
  }) async {
    final map = await call('sftp.read', {'host': host, 'path': path, 'offset': offset, 'length': length}, const Duration(seconds: 60))
        as Map<String, dynamic>;
    return (data: base64Decode(map['data_base64'] as String? ?? ''), eof: map['eof'] as bool? ?? true);
  }

  Future<void> sftpWrite({
    required String host,
    required String path,
    required List<int> data,
    int offset = 0,
    bool truncate = false,
  }) async {
    await call('sftp.write', <String, dynamic>{
      'host': host,
      'path': path,
      'data_base64': base64Encode(data),
      'offset': offset,
      'truncate': truncate,
    }, const Duration(seconds: 60));
  }

  Future<void> sftpMkdir({
    required String host,
    required String path,
    bool parents = false,
  }) async {
    await _sftpCall('sftp.mkdir', {
      'host': host,
      'path': path,
      if (parents) 'parents': true,
    });
  }

  /// [recursive]: a folder with everything in it (links inside are removed, not
  /// followed).
  Future<void> sftpRemove({
    required String host,
    required String path,
    bool isDir = false,
    bool recursive = false,
  }) async {
    await _sftpCall('sftp.remove', {
      'host': host,
      'path': path,
      'is_dir': isDir,
      if (recursive) 'recursive': true,
    }, _longCall);
  }

  /// Recursive operations on big trees take a while.
  static const _longCall = Duration(minutes: 30);

  /// Like [call], with a clear message when the daemon predates the method
  /// (it was started by an older Termaxal and keeps running across updates).
  Future<dynamic> _sftpCall(String method, Map<String, dynamic> params, [Duration? timeout]) async {
    try {
      return await call(method, params, timeout ?? const Duration(seconds: 60));
    } on RpcException catch (e) {
      if (e.code == -32601) throw DaemonTooOldException(method);
      rethrow;
    }
  }

  /// Null `entry` when nothing exists at [path].
  Future<({SftpEntry? entry, String? linkTarget})> sftpStat({
    required String host,
    required String path,
    bool follow = false,
  }) async {
    final m = await _sftpCall('sftp.stat', {'host': host, 'path': path, 'follow': follow}) as Map<String, dynamic>;
    final e = m['entry'] as Map<String, dynamic>?;
    return (
      entry: m['exists'] == true && e != null ? SftpEntry.fromJson(e) : null,
      linkTarget: m['link_target'] as String?,
    );
  }

  /// Everything below [path]; each entry's [SftpEntry.path] is relative to it.
  Future<({String root, List<SftpEntry> entries, bool truncated})> sftpWalk({
    required String host,
    required String path,
    int maxEntries = 200000,
  }) async {
    final m = await _sftpCall('sftp.walk', {'host': host, 'path': path, 'max_entries': maxEntries}, _longCall)
        as Map<String, dynamic>;
    return (
      root: m['root'] as String? ?? path,
      entries: ((m['entries'] as List?) ?? []).map((e) => SftpEntry.fromJson(e as Map<String, dynamic>)).toList(),
      truncated: m['truncated'] == true,
    );
  }

  Future<void> sftpRename({
    required String host,
    required String from,
    required String to,
    bool overwrite = false,
  }) async {
    await _sftpCall('sftp.rename', {'host': host, 'from': from, 'to': to, 'overwrite': overwrite});
  }

  Future<void> sftpSetstat({required String host, required String path, int? permissions, int? mtime}) async {
    await _sftpCall('sftp.setstat', {
      'host': host,
      'path': path,
      if (permissions != null) 'permissions': permissions,
      if (mtime != null) 'mtime': mtime,
    });
  }

  /// Copies on the server (files or whole folders), keeping modes and times.
  Future<({int files, int bytes})> sftpCopy({
    required String host,
    required String from,
    required String to,
    bool overwrite = false,
  }) async {
    final m = await _sftpCall('sftp.copy', {'host': host, 'from': from, 'to': to, 'overwrite': overwrite}, _longCall)
        as Map<String, dynamic>;
    return (files: m['files'] as int? ?? 0, bytes: m['bytes'] as int? ?? 0);
  }

  Future<VaultStatus> getVaultStatus() async {
    final res = await call('vault.status');
    return VaultStatus.fromJson(res as Map<String, dynamic>);
  }

  Future<void> vaultInit(String passphrase) async {
    await call('vault.init', {'passphrase': passphrase});
  }

  Future<VaultStatus> vaultUnlock(String passphrase) async {
    final res = await call('vault.unlock', {'passphrase': passphrase});
    return VaultStatus.fromJson(res as Map<String, dynamic>);
  }

  Future<void> vaultLock() async {
    await call('vault.lock');
  }

  Future<VaultData> vaultList() async {
    final res = await call('vault.list');
    return VaultData.fromJson(res as Map<String, dynamic>);
  }

  Future<void> vaultAddHost(VaultHost host) async {
    await call('vault.add_host', host.toJson());
  }

  Future<void> vaultRemoveHost(String alias) async {
    await call('vault.remove_host', {'alias': alias});
  }

  Future<void> vaultAddPreset(VaultPreset preset) async {
    await call('vault.add_preset', preset.toJson());
  }

  Future<void> vaultRemovePreset(String name) async {
    await call('vault.remove_preset', {'name': name});
  }

  Future<List<dynamic>> vaultApplyPreset(String name, {bool persist = true}) async {
    final res = await call('vault.apply_preset', {
      'name': name,
      'persist': persist,
    });
    return (res as List<dynamic>?) ?? [];
  }

  Future<VaultSyncStatus> vaultSyncStatus() async {
    final res = await call('vault.sync_status');
    return VaultSyncStatus.fromJson(res as Map<String, dynamic>);
  }

  Future<void> vaultSyncConfigGit({
    required String remoteUrl,
    String branch = 'main',
  }) async {
    await call('vault.sync_config', {
      'type': 'git',
      'remote_url': remoteUrl,
      'branch': branch,
    });
  }

  Future<void> vaultSyncConfigFile({
    required String destinationPath,
  }) async {
    await call('vault.sync_config', {
      'type': 'file',
      'destination_path': destinationPath,
    });
  }

  Future<void> vaultSyncPush() async {
    await call('vault.sync_push');
  }

  Future<bool> vaultSyncPull() async {
    final res = await call('vault.sync_pull');
    final map = res as Map<String, dynamic>;
    return map['updated'] as bool? ?? false;
  }

  // --- Network Probing & Discovery ---

  Future<List<NetworkInterfaceInfo>> getInterfaces() async {
    final res = await call('probe.interfaces');
    final list = (res as List<dynamic>?) ?? [];
    return list
        .map((e) => NetworkInterfaceInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<ProbeScanResult> runProbeScan({
    int? port,
    int? timeoutMs,
    List<String>? customTargets,
    bool scanSubnet = true,
  }) async {
    final res = await call('probe.scan', {
      if (port != null) 'port': port,
      if (timeoutMs != null) 'timeout_ms': timeoutMs,
      if (customTargets != null) 'custom_targets': customTargets,
      'scan_subnet': scanSubnet,
    });
    return ProbeScanResult.fromJson(res as Map<String, dynamic>);
  }

  // --- SSH Key Management ---

  Future<List<SshKeyInfo>> listKeys() async {
    final res = await call('key.list');
    final list = (res as List<dynamic>?) ?? [];
    return list
        .map((e) => SshKeyInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<KeyGenResult> generateKeyPair({
    String? algorithm,
    String? name,
    String? comment,
    String? passphrase,
    bool saveToDisk = true,
  }) async {
    final res = await call('key.generate', {
      if (algorithm != null) 'algorithm': algorithm,
      if (name != null) 'name': name,
      if (comment != null) 'comment': comment,
      if (passphrase != null && passphrase.isNotEmpty) 'passphrase': passphrase,
      'save_to_disk': saveToDisk,
    });
    return KeyGenResult.fromJson(res as Map<String, dynamic>);
  }

  Future<KeyExportResult> exportKey(String nameOrPath) async {
    final res = await call('key.export', {'name_or_path': nameOrPath});
    return KeyExportResult.fromJson(res as Map<String, dynamic>);
  }

  /// Installs a local SSH public key on [host] using a one-time [password]
  /// (`ssh-copy-id` flow). Password is ephemeral and never persisted.
  Future<KeyInstallResult> installKey({
    required String host,
    required String password,
    String? keyNameOrPath,
    bool generateIfMissing = true,
    bool forceGenerate = false,
    String? keyPassphrase,
    String? trustHostKey,
  }) async {
    final res = await call('key.install', {
      'host': host,
      'password': password,
      if (keyNameOrPath != null && keyNameOrPath.isNotEmpty)
        'key_name_or_path': keyNameOrPath,
      'generate_if_missing': generateIfMissing,
      'force_generate': forceGenerate,
      if (keyPassphrase != null && keyPassphrase.isNotEmpty)
        'key_passphrase': keyPassphrase,
      if (trustHostKey != null && trustHostKey.isNotEmpty)
        'trust_host_key': trustHostKey,
    });
    return KeyInstallResult.fromJson(res as Map<String, dynamic>);
  }

  // --- Universal Importer ---

  Future<String> importDetect(String content, {String? fileHint}) async {
    final res = await call('import.detect', {
      'content': content,
      if (fileHint != null) 'file_hint': fileHint,
    });
    final map = res as Map<String, dynamic>;
    return map['format'] as String? ?? 'auto';
  }

  Future<ImportResult> importParse(
    String content, {
    String format = 'auto',
    String? sourceName,
  }) async {
    final res = await call('import.parse', {
      'content': content,
      'format': format,
      if (sourceName != null) 'source_name': sourceName,
    });
    return ImportResult.fromJson(res as Map<String, dynamic>);
  }

  Future<DesktopScanReport> importScanDesktop() async {
    final res = await call('import.scan_desktop');
    return DesktopScanReport.fromJson(res as Map<String, dynamic>);
  }

  Future<ImportCommitResult> importCommit({
    List<VaultHost> hosts = const [],
    List<VaultPreset> presets = const [],
    bool toVault = true,
    bool toSshConfig = false,
  }) async {
    final res = await call('import.commit', {
      'hosts': hosts.map((h) => h.toJson()).toList(),
      'presets': presets.map((p) => p.toJson()).toList(),
      'to_vault': toVault,
      'to_ssh_config': toSshConfig,
    });
    return ImportCommitResult.fromJson(res as Map<String, dynamic>);
  }

  Future<Map<String, dynamic>> importKey({
    required String name,
    required String privateKey,
    String? publicKey,
  }) async {
    final res = await call('import.key', {
      'name': name,
      'private_key': privateKey,
      if (publicKey != null) 'public_key': publicKey,
    });
    return res as Map<String, dynamic>;
  }
}
