import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/models/models.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/switchboard_view.dart';

class _FakeClient extends TermaxalClient {
  int calls = 0;
  int inFlight = 0;
  int maxInFlight = 0;
  Duration delay = Duration.zero;

  @override
  Future<List<TunnelInfo>> listTunnels() async {
    calls++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    inFlight--;
    return [];
  }
}

Widget _app(_FakeClient c, {bool visible = true, bool show = true}) => MaterialApp(
      home: show
          ? IndexedStack(
              index: visible ? 0 : 1,
              children: [
                TickerMode(
                  enabled: visible,
                  child: SwitchboardView(client: c, onRefresh: () {}),
                ),
                const SizedBox(),
              ],
            )
          : const SizedBox(),
    );

void main() {
  testWidgets('polls every 2.5s while visible, pauses when hidden, resumes, stops on dispose', (tester) async {
    final c = _FakeClient();
    await tester.pumpWidget(_app(c));
    await tester.pump();
    expect(c.calls, 1);

    await tester.pump(const Duration(milliseconds: 2500));
    expect(c.calls, 2);
    await tester.pump(const Duration(milliseconds: 2500));
    expect(c.calls, 3);

    await tester.pumpWidget(_app(c, visible: false));
    await tester.pump(const Duration(seconds: 10));
    expect(c.calls, 3);

    await tester.pumpWidget(_app(c));
    await tester.pump();
    expect(c.calls, 4);
    await tester.pump(const Duration(milliseconds: 2500));
    expect(c.calls, 5);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 10));
    expect(c.calls, 5);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(c.calls, 6);

    await tester.pumpWidget(_app(c, show: false));
    await tester.pump(const Duration(seconds: 10));
    expect(c.calls, 6);
  });

  testWidgets('does not overlap requests when listTunnels is slow', (tester) async {
    final c = _FakeClient()..delay = const Duration(seconds: 6);
    await tester.pumpWidget(_app(c));
    await tester.pump(const Duration(seconds: 20));
    await tester.pump(const Duration(seconds: 20));
    expect(c.maxInFlight, 1);
    expect(c.calls, greaterThan(1));
    await tester.pumpWidget(_app(c, show: false));
    await tester.pump(const Duration(seconds: 10));
  });
}
