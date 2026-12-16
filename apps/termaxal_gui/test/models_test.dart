import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/models/models.dart';

void main() {
  group('Probing models test', () {
    test('NetworkInterfaceInfo serialization', () {
      final json = {
        'name': 'tailscale0',
        'kind': 'tailscale',
        'label': 'Tailscale Mesh VPN (tailscale0)',
        'ips': ['100.80.90.100'],
        'is_up': true,
      };

      final info = NetworkInterfaceInfo.fromJson(json);
      expect(info.name, 'tailscale0');
      expect(info.kind, 'tailscale');
      expect(info.ips, ['100.80.90.100']);
      expect(info.isUp, true);

      final out = info.toJson();
      expect(out['name'], 'tailscale0');
      expect(out['kind'], 'tailscale');
    });

    test('DiscoveredTarget serialization', () {
      final json = {
        'host': '192.168.1.50',
        'port': 22,
        'network_kind': 'lan',
        'banner': 'SSH-2.0-OpenSSH_9.6',
        'latency_ms': 12,
        'alias_suggestion': 'lan-192-168-1-50',
      };

      final target = DiscoveredTarget.fromJson(json);
      expect(target.host, '192.168.1.50');
      expect(target.port, 22);
      expect(target.networkKind, 'lan');
      expect(target.latencyMs, 12);
      expect(target.banner, 'SSH-2.0-OpenSSH_9.6');
    });

    test('ProbeScanResult deserialization', () {
      final json = {
        'interfaces': [
          {
            'name': 'wt0',
            'kind': 'netbird',
            'label': 'NetBird WireTrustee VPN (wt0)',
            'ips': ['100.100.1.2'],
            'is_up': true,
          }
        ],
        'discovered_targets': [
          {
            'host': '100.100.1.2',
            'port': 22,
            'network_kind': 'netbird',
            'latency_ms': 25,
            'alias_suggestion': 'nb-devbox',
          }
        ],
        'tailscale_peers_count': 0,
        'netbird_peers_count': 1,
        'scanned_hosts_count': 5,
        'duration_ms': 120,
        'timestamp': 1700000000,
      };

      final res = ProbeScanResult.fromJson(json);
      expect(res.interfaces.length, 1);
      expect(res.interfaces.first.kind, 'netbird');
      expect(res.discoveredTargets.length, 1);
      expect(res.discoveredTargets.first.latencyMs, 25);
    });
  });

  group('SSH Key models test', () {
    test('SshKeyInfo serialization', () {
      final json = {
        'name': 'id_ed25519',
        'path': '/home/user/.ssh/id_ed25519',
        'pub_path': '/home/user/.ssh/id_ed25519.pub',
        'algorithm': 'ED25519',
        'comment': 'user@termaxal',
        'public_key': 'ssh-ed25519 AAAAC3... user@termaxal',
        'fingerprint': 'SHA256:abcd...',
        'has_passphrase': false,
      };

      final key = SshKeyInfo.fromJson(json);
      expect(key.name, 'id_ed25519');
      expect(key.algorithm, 'ED25519');
      expect(key.fingerprint, 'SHA256:abcd...');

      final out = key.toJson();
      expect(out['name'], 'id_ed25519');
      expect(out['algorithm'], 'ED25519');
    });

    test('KeyGenResult and KeyExportResult', () {
      final genJson = {
        'key': {
          'name': 'id_ed25519',
          'path': '/home/user/.ssh/id_ed25519',
          'algorithm': 'ED25519',
          'comment': 'user@termaxal',
          'public_key': 'ssh-ed25519 AAA... user@termaxal',
          'fingerprint': 'SHA256:xyz',
          'has_passphrase': false,
        },
        'authorized_keys_line': 'ssh-ed25519 AAA... user@termaxal',
        'distribution_cmd': 'ssh-copy-id -i ~/.ssh/id_ed25519.pub user@host',
      };

      final gen = KeyGenResult.fromJson(genJson);
      expect(gen.key.name, 'id_ed25519');
      expect(gen.authorizedKeysLine, 'ssh-ed25519 AAA... user@termaxal');
      expect(gen.distributionCmd, contains('ssh-copy-id'));
    });
  });

  group('ViewTabDef test', () {
    test('ViewTabDef copyWith and displayTitle', () {
      final tab = ViewTabDef(
        id: 'terminal',
        defaultTitle: 'Terminal',
        iconCodePoint: 0xe62a,
      );
      expect(tab.displayTitle, 'Terminal');

      final renamed = tab.copyWith(customTitle: 'Dev Shell');
      expect(renamed.displayTitle, 'Dev Shell');
      expect(renamed.defaultTitle, 'Terminal');

      final hidden = tab.copyWith(isVisible: false);
      expect(hidden.isVisible, false);
    });
  });
}
