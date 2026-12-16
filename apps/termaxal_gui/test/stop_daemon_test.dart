import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/update_service.dart';

void main() {
  test('stopDaemon sends daemon.shutdown and waits until the socket is gone', () async {
    final dir = await Directory.systemTemp.createTemp('tmx-stop');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/d.sock';
    final server = await ServerSocket.bind(InternetAddress(path, type: InternetAddressType.unix), 0);
    String? method;
    server.listen((client) {
      client.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) async {
        method = (jsonDecode(line) as Map)['method'] as String;
        // Exit like the daemon: a moment later, drop the socket and connections.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await server.close();
        client.destroy();
      });
    });

    final sw = Stopwatch()..start();
    await UpdateService.stopDaemon(socketPath: path);
    expect(method, 'daemon.shutdown');
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
    await expectLater(Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0), throwsA(anything));
  });

  test('stopDaemon returns at once when no daemon runs', () async {
    final sw = Stopwatch()..start();
    await UpdateService.stopDaemon(socketPath: '${Directory.systemTemp.path}/no-such-termaxal.sock');
    expect(sw.elapsed, lessThan(const Duration(seconds: 1)));
  });
}
