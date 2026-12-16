import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/main.dart';
import 'package:termaxal_gui/services/connectivity_service.dart';
import 'package:termaxal_gui/widgets/status_indicator.dart';

void main() {
  test('each LatencyQuality has a distinct non-dot icon and label', () {
    final icons = <IconData>{};
    final labels = <String>{};
    for (final q in LatencyQuality.values) {
      final v = latencyStatusVisual(q);
      expect(v.icon, isNot(Icons.circle));
      expect(v.label, isNotEmpty);
      icons.add(v.icon);
      labels.add(v.label);
    }
    expect(icons.length, LatencyQuality.values.length);
    expect(labels.length, LatencyQuality.values.length);
  });

  testWidgets('LatencyStatusPill renders icon and text for idle and measured states', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              LatencyStatusPill(
                latencyMs: null,
                quality: LatencyQuality.unknown,
                fontSize: 12,
              ),
              LatencyStatusPill(
                latencyMs: 25,
                quality: LatencyQuality.optimal,
                fontSize: 12,
              ),
              LatencyStatusPill(
                latencyMs: 185,
                quality: LatencyQuality.critical,
                fontSize: 12,
                showPredictiveBolt: true,
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.byIcon(Icons.help_outline), findsOneWidget);
    expect(find.text('Idle'), findsOneWidget);

    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    expect(find.text('25ms'), findsOneWidget);

    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    expect(find.text('185ms'), findsOneWidget);
    expect(find.text('⚡'), findsOneWidget);
  });

  testWidgets('UpdateAlertBadge renders accessible ! symbol', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: UpdateAlertBadge()),
      ),
    );

    expect(find.text('!'), findsOneWidget);
    expect(find.bySemanticsLabel('Update available'), findsOneWidget);
  });

  testWidgets('MainScreen displays text/icon status indicators rather than bare dots', (tester) async {
    await tester.pumpWidget(const TermaxalApp());

    // Desktop sidebar renders explicit Idle label and Offline/Online label alongside icons.
    final rail = find.byType(NavigationRail);
    expect(find.descendant(of: rail, matching: find.text('Idle')), findsOneWidget);
    expect(find.descendant(of: rail, matching: find.byIcon(Icons.help_outline)), findsOneWidget);
    expect(find.descendant(of: rail, matching: find.text('Offline')), findsOneWidget);
    expect(find.descendant(of: rail, matching: find.byIcon(Icons.cloud_off)), findsOneWidget);
  });
}
