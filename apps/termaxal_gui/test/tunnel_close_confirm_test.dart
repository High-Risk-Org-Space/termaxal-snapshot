import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/models/models.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/switchboard_view.dart';

class _FakeClient extends TermaxalClient {
  _FakeClient(this.active);
  final int active;
  final closed = <int>[];

  @override
  Future<List<TunnelInfo>> listTunnels() async => [
        TunnelInfo.fromJson({'id': 5, 'active_connections': active, 'total_connections': active}),
      ];

  @override
  Future<void> tunnelDown(int id) async => closed.add(id);
}

void main() {
  Future<_FakeClient> open(WidgetTester tester, int active) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final c = _FakeClient(active);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SwitchboardView(client: c, onRefresh: () {}))));
    await tester.pumpAndSettle();
    return c;
  }

  testWidgets('active connections: confirm required, cancel keeps tunnel', (tester) async {
    final c = await open(tester, 2);
    await tester.tap(find.byTooltip('Close Tunnel'));
    await tester.pumpAndSettle();
    expect(find.text('Close tunnel 5?'), findsOneWidget);
    expect(c.closed, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(c.closed, isEmpty);

    await tester.tap(find.byTooltip('Close Tunnel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close tunnel'));
    await tester.pumpAndSettle();
    expect(c.closed, [5]);
  });

  testWidgets('idle tunnel closes immediately', (tester) async {
    final c = await open(tester, 0);
    await tester.tap(find.byTooltip('Close Tunnel'));
    await tester.pumpAndSettle();
    expect(find.text('Close tunnel 5?'), findsNothing);
    expect(c.closed, [5]);
  });
}
