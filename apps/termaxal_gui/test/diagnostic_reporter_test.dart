import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/diagnostic_reporter.dart';

void main() {
  setUp(() {
    DiagnosticReporter.clearLogs();
  });

  test('sanitize strips Windows/Unix paths, IPs, usernames, aliases, and secrets', () {
    const sample = r'''
Operation failed: Connect to SSH Shell (100.101.219.74): RpcException(-32012): authentication failed for Lwhy_ at 100.101.219.74:22 (username source: ssh_config Host 'fedora' (via Tailscale peer 'fedora')); tried ["agent unavailable (early eof)", "key:C:\\Users\\Lwhy_\\.ssh\\id_ed25519 unusable"]
Executable: C:\Users\alice\Downloads\termaxal-gui-windows-x64\termaxal_gui.exe
Unix path: /home/alice/.ssh/id_ed25519 and /Users/bob/Downloads/app
Login as 'alice' rejected - Server accepts public keys for 'alice'
ssh-copy-id -i ~/.ssh/id_ed25519.pub alice@100.80.250.31
Bearer eyJhbGciOiJIUzI1NiJ9.secret.sig
password=supersecret
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyMaterialForTestingOnly user@laptop
''';

    final cleaned = DiagnosticReporter.sanitize(sample);

    expect(cleaned, isNot(contains('100.101.219.74')));
    expect(cleaned, isNot(contains('100.80.250.31')));
    expect(cleaned, isNot(contains('Lwhy_')));
    expect(cleaned, isNot(contains('alice')));
    expect(cleaned, isNot(contains('bob')));
    expect(cleaned, isNot(contains("'fedora'")));
    expect(cleaned, isNot(contains('supersecret')));
    expect(cleaned, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
    expect(cleaned, isNot(contains('AAAAC3NzaC1lZDI1NTE5')));

    // Technical details remain intact.
    expect(cleaned, contains('RpcException(-32012)'));
    expect(cleaned, contains('agent unavailable (early eof)'));
    expect(cleaned, contains('id_ed25519'));
    expect(cleaned, contains('<HOME>'));
    expect(cleaned, contains('<ip>'));
    expect(cleaned, contains('<user>'));
    expect(cleaned, contains(':22'));
  });

  test('sanitize preserves loopback addresses and log timestamps', () {
    const line = '[10:15:48] [INFO] connected to 127.0.0.1:2222 and ::1';
    final cleaned = DiagnosticReporter.sanitize(line);
    expect(cleaned, contains('[10:15:48]'));
    expect(cleaned, contains('127.0.0.1:2222'));
    expect(cleaned, contains('::1'));
  });

  test('generateReport redacts context, directions, and omits empty stack traces', () {
    DiagnosticReporter.error(
      'Operation failed: Connect to SSH Shell (100.80.250.31)',
      error: "authentication failed for alice at 100.80.250.31:22",
      stack: StackTrace.empty,
    );

    final report = DiagnosticReporter.generateReport(
      operation: 'Connect to SSH Shell (100.101.219.74)',
      error: r'authentication failed for Lwhy_ at 100.101.219.74:22; key:C:\Users\alice\.ssh\id_ed25519',
      stackTrace: StackTrace.empty,
      contextData: {
        'Host': '100.101.219.74',
        'Resolved username': 'Lwhy_ (source: local OS user)',
        'Target': '100.101.219.74:22',
      },
      directions: [
        "Login as 'alice' rejected (username source: saved ssh_config Host 'fedora')",
      ],
    );

    expect(report, isNot(contains('100.101.219.74')));
    expect(report, isNot(contains('100.80.250.31')));
    expect(report, isNot(contains('Lwhy_')));
    expect(report, isNot(contains('alice')));
    expect(report, isNot(contains("'fedora'")));
    expect(report, isNot(contains('## STACK TRACE')));
    expect(report, isNot(contains('[DEBUG]')));
    expect(report, contains('- Target: <host>:22'));
    expect(report, contains('- Resolved username: <user> (source: local OS user)'));
  });
}
