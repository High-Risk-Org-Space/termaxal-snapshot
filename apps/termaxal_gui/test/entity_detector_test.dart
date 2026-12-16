import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/entity_detector.dart';

void main() {
  group('EntityDetector tests', () {
    test('detects host:port and explicit port phrases', () {
      const sample = '''
        Listening on 0.0.0.0:8188
        WebUI available at localhost:3000
        Postgres bound to port 5432
      ''';
      final tracker = SessionEntityTracker();
      tracker.ingest(sample);

      final ports = tracker.ports.map((p) => p.port).toList();
      expect(ports, containsAll([8188, 3000, 5432]));
    });

    test('detects URLs with and without ports', () {
      const sample = '''
        Check http://127.0.0.1:8000/api/v1
        Documentation at https://github.com/High-Risk-Org-Space/termaxal
      ''';
      final tracker = SessionEntityTracker();
      tracker.ingest(sample);

      final urls = tracker.urls.map((u) => u.value).toList();
      expect(urls, contains('http://127.0.0.1:8000/api/v1'));
      expect(urls, contains('https://github.com/High-Risk-Org-Space/termaxal'));
    });

    test('detects IPv4 addresses and ignores loopback/zeros', () {
      const sample = '''
        Connected to 192.168.1.100 from 10.0.0.45
        Ignoring 127.0.0.1 and 0.0.0.0
      ''';
      final tracker = SessionEntityTracker();
      tracker.ingest(sample);

      final ips = tracker.entities.where((e) => e.type == EntityType.ip).map((e) => e.value).toList();
      expect(ips, contains('192.168.1.100'));
      expect(ips, contains('10.0.0.45'));
      expect(ips, isNot(contains('127.0.0.1')));
    });

    test('detects unix file paths', () {
      const sample = '''
        Loaded config from /etc/termaxal/config.yaml
        Log written to /var/log/syslog
        User script at ~/scripts/deploy.sh
      ''';
      final tracker = SessionEntityTracker();
      tracker.ingest(sample);

      final files = tracker.files.map((f) => f.path).toList();
      expect(files, contains('/etc/termaxal/config.yaml'));
      expect(files, contains('/var/log/syslog'));
      expect(files, contains('~/scripts/deploy.sh'));
    });
  });
}
