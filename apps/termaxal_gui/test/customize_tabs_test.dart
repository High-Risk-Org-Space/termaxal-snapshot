import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/main.dart';

// Compact (phone) layout regression: hiding a tab in Customize Tabs must
// apply to the bottom NavigationBar and persist when the dialog reopens.
// The emulator integration test covers the same flow on-device.
void main() {
  testWidgets('customize tabs toggle applies and restores (compact)',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Pump in steps, not one long pump: a single pump(duration) draws one
    // frame at the end, so a route animation (More bottom sheet, dialog)
    // has only just started on that frame and its content is still
    // off-screen below the viewport, where tap() misses it.
    Future<void> settle() async {
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(const TermaxalApp());
    await settle();
    expect(find.byType(NavigationBar), findsOneWidget);

    List<String> destinationLabels() => find
        .byType(NavigationDestination)
        .evaluate()
        .map((e) => (e.widget as NavigationDestination).label)
        .toList();
    expect(destinationLabels(), contains('SFTP'));

    final sftpSwitch = find.byKey(const ValueKey('tab-visibility-sftp'));
    final applyButton = find.byKey(const ValueKey('customize-tabs-apply'));

    Future<void> openCustomizeTabs() async {
      await tester.tap(find.text('More'));
      await settle();
      await tester.tap(find.text('Customize Tabs'));
      await settle();
      expect(find.text('Customize View Tabs'), findsOneWidget);
      expect(sftpSwitch, findsOneWidget);
    }

    await openCustomizeTabs();
    expect(tester.widget<Switch>(sftpSwitch).value, isTrue);
    await tester.ensureVisible(sftpSwitch);
    await settle();
    await tester.tap(sftpSwitch);
    await settle();
    expect(tester.widget<Switch>(sftpSwitch).value, isFalse);
    await tester.tap(applyButton);
    await settle();
    expect(find.text('Customize View Tabs'), findsNothing);
    expect(destinationLabels(), isNot(contains('SFTP')));

    // Reopen: applied value stuck; restore it.
    await openCustomizeTabs();
    expect(tester.widget<Switch>(sftpSwitch).value, isFalse,
        reason: 'applied tab visibility should persist');
    await tester.ensureVisible(sftpSwitch);
    await settle();
    await tester.tap(sftpSwitch);
    await settle();
    expect(tester.widget<Switch>(sftpSwitch).value, isTrue);
    await tester.tap(applyButton);
    await settle();
    expect(destinationLabels(), contains('SFTP'));

    // ToolsView auto-runs its feature self-tests on mount (keep-mounted
    // stack); each check carries a 10s timeout timer and the first two run
    // sequentially, so advance the fake clock past both before disposing,
    // or the pending-timer invariant fails the test.
    await tester.pump(const Duration(seconds: 25));

    // Dispose so periodic pollers do not outlive the test.
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
