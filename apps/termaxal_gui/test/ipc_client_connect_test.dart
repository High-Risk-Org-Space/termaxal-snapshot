// Concurrent connect() calls share one attempt: at startup several views
// fire RPCs at once and each auto-connects, so they must not disconnect
// each other's socket mid-handshake.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';

void main() {
  test('concurrent connect calls open one socket', () async {
    final dir = await Directory.systemTemp.createTemp('termaxal-ipc-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/d.sock';
    var connections = 0;
    final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);
    server.listen((socket) {
      connections++;
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        final req = jsonDecode(line) as Map<String, dynamic>;
        socket.write('${jsonEncode({
              'jsonrpc': '2.0',
              'id': req['id'],
              'result': {'ok': true},
            })}\n');
      });
    });

    final client = TermaxalClient();
    addTearDown(client.disconnect);

    // The startup race: several callers connect at the same time.
    await Future.wait([
      client.connect(path),
      client.connect(path),
      client.connect(path),
    ]);
    expect(client.isConnected, isTrue);
    expect(connections, 1);

    // Already connected to the same endpoint: still a no-op, and RPCs work.
    await client.connect(path);
    expect(connections, 1);
    final res = await client.call('daemon.status');
    expect((res as Map)['ok'], isTrue);

    // A forced reconnect (daemon restart) opens a fresh socket.
    await client.disconnect();
    await client.connect(path);
    expect(connections, 2);
    expect(client.isConnected, isTrue);
  });
}
