import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/main.dart' show formatDaemonStatusBadgeSummary;
import 'package:termaxal_gui/models/models.dart';
import 'package:termaxal_gui/services/diagnostic_reporter.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/diagnostic_dialog.dart';

void main() {
  group('formatUptime', () {
    test('handles zero and negative values', () {
      expect(formatUptime(0), '0s');
      expect(formatUptime(-1), '0s');
      expect(formatUptime(-3661), '0s');
    });

    test('formats seconds only', () {
      expect(formatUptime(1), '1s');
      expect(formatUptime(45), '45s');
      expect(formatUptime(59), '59s');
    });

    test('formats minutes and seconds', () {
      expect(formatUptime(60), '1m');
      expect(formatUptime(61), '1m 1s');
      expect(formatUptime(125), '2m 5s');
      expect(formatUptime(3599), '59m 59s');
    });

    test('formats hours, minutes, and seconds', () {
      expect(formatUptime(3600), '1h');
      expect(formatUptime(3601), '1h 1s');
      expect(formatUptime(3660), '1h 1m');
      expect(formatUptime(3661), '1h 1m 1s');
      expect(formatUptime(7322), '2h 2m 2s');
    });

    test('formats days, hours, minutes, and seconds', () {
      expect(formatUptime(86400), '1d');
      expect(formatUptime(86401), '1d 1s');
      expect(formatUptime(86461), '1d 1m 1s');
      expect(formatUptime(90061), '1d 1h 1m 1s');
      expect(formatUptime(172800), '2d');
    });
  });

  group('TermaxalClient.defaultLogPath', () {
    test('computes Windows LOCALAPPDATA log path', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: {r'LOCALAPPDATA': r'C:\Users\alice\AppData\Local'},
          isWindows: true,
          isAndroid: false,
          tempDirPath: r'C:\Temp',
        ),
        r'C:\Users\alice\AppData\Local\Termaxal\termaxald.log',
      );
      expect(
        TermaxalClient.defaultLogPath(
          environment: {r'LOCALAPPDATA': r'C:\Users\alice\AppData\Local\'},
          isWindows: true,
          isAndroid: false,
          tempDirPath: r'C:\Temp',
        ),
        r'C:\Users\alice\AppData\Local\Termaxal\termaxald.log',
      );
    });

    test('prefers XDG_STATE_HOME on Unix', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: {
            'XDG_STATE_HOME': '/var/state/',
            'HOME': '/home/alice',
          },
          isWindows: false,
          isAndroid: false,
          tempDirPath: '/tmp',
        ),
        '/var/state/termaxal/termaxald.log',
      );
    });

    test('uses TERMAXAL_HOME before HOME on Unix', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: {
            'TERMAXAL_HOME': '/opt/termaxal-home',
            'HOME': '/home/alice',
          },
          isWindows: false,
          isAndroid: false,
          tempDirPath: '/tmp',
        ),
        '/opt/termaxal-home/.local/state/termaxal/termaxald.log',
      );
    });

    test('falls back to HOME/.local/state on Unix', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: {'HOME': '/home/alice'},
          isWindows: false,
          isAndroid: false,
          tempDirPath: '/tmp',
        ),
        '/home/alice/.local/state/termaxal/termaxald.log',
      );
    });

    test('computes Android embedded log path', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: const {},
          isWindows: false,
          isAndroid: true,
          tempDirPath: '/data/user/0/com.termaxal.app/cache',
        ),
        '/data/user/0/com.termaxal.app/files/.local/state/termaxal/termaxald.log',
      );
    });

    test('falls back to temp directory when environment variables are absent', () {
      expect(
        TermaxalClient.defaultLogPath(
          environment: const {},
          isWindows: false,
          isAndroid: false,
          tempDirPath: '/tmp',
        ),
        '/tmp/termaxal/termaxald.log',
      );
    });
  });

  group('formatDaemonStatusBadgeSummary', () {
    test('returns empty string when both counts are zero', () {
      expect(formatDaemonStatusBadgeSummary(0, 0), '');
    });

    test('spells out tunnel and session labels in full with singular/plural', () {
      expect(formatDaemonStatusBadgeSummary(1, 1), ' · 1 tunnel · 1 session');
      expect(formatDaemonStatusBadgeSummary(2, 3), ' · 2 tunnels · 3 sessions');
      expect(formatDaemonStatusBadgeSummary(1, 0), ' · 1 tunnel · 0 sessions');
      expect(formatDaemonStatusBadgeSummary(0, 1), ' · 0 tunnels · 1 session');
    });
  });

  group('DiagnosticReporter default log path', () {
    test('default report directions reference client-computed log path instead of /tmp/termaxal-*', () {
      DiagnosticReporter.clearLogs();
      final report = DiagnosticReporter.generateReport(
        operation: 'Check daemon',
        error: 'connection refused',
      );
      expect(report, contains('termaxald.log'));
      expect(report, isNot(contains('/tmp/termaxal-*/termaxald.log')));
    });
  });

  group('DiagnosticDialog widget', () {
    testWidgets('shows fallback directions with computed log path when directions are empty', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DiagnosticDialog(
              operation: 'Test Operation',
              error: 'Boom',
              directions: [],
            ),
          ),
        ),
      );

      final expectedLogPath = TermaxalClient.defaultLogPath();
      expect(find.textContaining(expectedLogPath), findsWidgets);
      expect(find.textContaining('/tmp/termaxal-*'), findsNothing);
    });

    testWidgets('renders explicit advice banner when advice is supplied', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DiagnosticDialog(
              operation: 'SSH Connect',
              error: 'Permission denied',
              advice: 'Install your SSH key on the remote host and retry.',
              directions: ['Verify your username.'],
            ),
          ),
        ),
      );

      expect(find.text('Install your SSH key on the remote host and retry.'), findsOneWidget);
      expect(find.byIcon(Icons.lightbulb_outline), findsOneWidget);
    });

    testWidgets('surfaces Recommended action from contextData as advice when advice is omitted', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DiagnosticDialog(
              operation: 'SSH Connect',
              error: 'Auth failed',
              directions: ['Check credentials.'],
              contextData: {
                'Recommended action': 'Try connecting as ubuntu instead.',
              },
            ),
          ),
        ),
      );

      expect(find.text('Try connecting as ubuntu instead.'), findsOneWidget);
      expect(find.byIcon(Icons.lightbulb_outline), findsOneWidget);
    });
  });
}
