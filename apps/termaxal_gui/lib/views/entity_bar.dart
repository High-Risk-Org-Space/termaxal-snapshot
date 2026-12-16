import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/entity_detector.dart';
import '../services/ipc_client.dart';
import '../theme/tokens.dart';

class EntityBar extends StatelessWidget {
  final List<DetectedEntity> entities;
  final String activeHost;
  final TermaxalClient client;
  final void Function(String path) onRevealPathInSftp;
  final void Function(String text) onInsertToTerminal;

  const EntityBar({
    super.key,
    required this.entities,
    required this.activeHost,
    required this.client,
    required this.onRevealPathInSftp,
    required this.onInsertToTerminal,
  });

  @override
  Widget build(BuildContext context) {
    if (entities.isEmpty) return const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      // The colour lives in the decoration: Container asserts when given both.
      decoration: const BoxDecoration(
        color: Color(0xFF131822),
        border: Border(
          bottom: BorderSide(color: Color(0xFF1F2633), width: 1),
        ),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.amberAccent.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.4)),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.radar, size: 12, color: Colors.amberAccent),
                SizedBox(width: 4),
                Text(
                  'DETECTED',
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.amberAccent),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: entities.map((entity) => _buildEntityChip(context, entity)).toList(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEntityChip(BuildContext context, DetectedEntity entity) {
    Color color;
    IconData icon;
    String label = entity.displayLabel;

    switch (entity.type) {
      case EntityType.port:
        color = Colors.amberAccent;
        icon = Icons.bolt;
        label = 'Forward :${entity.port}';
        break;
      case EntityType.url:
        color = Colors.cyanAccent;
        icon = Icons.link;
        break;
      case EntityType.filePath:
        color = Colors.lightGreenAccent;
        icon = Icons.description_outlined;
        break;
      case EntityType.ip:
        color = Colors.lightBlueAccent;
        icon = Icons.lan_outlined;
        break;
    }

    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        onTap: () => _handleEntityTap(context, entity),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: 0.4)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 12, color: color),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _handleEntityTap(BuildContext context, DetectedEntity entity) {
    switch (entity.type) {
      case EntityType.port:
        _showQuickTunnelDialog(context, entity.port ?? 8080);
        break;
      case EntityType.url:
        _showUrlActionSheet(context, entity);
        break;
      case EntityType.filePath:
        _showFilePathActionSheet(context, entity.path ?? entity.value);
        break;
      case EntityType.ip:
        _showIpActionSheet(context, entity.value);
        break;
    }
  }

  void _showQuickTunnelDialog(BuildContext context, int remotePort) {
    final localPortCtrl = TextEditingController(text: remotePort.toString());

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Row(
          children: [
            const Icon(Icons.bolt, color: Colors.amberAccent, size: 22),
            const SizedBox(width: 8),
            Text('Quick Forward Port :$remotePort'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Route traffic from host "$activeHost" port $remotePort to your local workstation through background daemon.',
              style: const TextStyle(fontSize: 12, color: Colors.white70),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: localPortCtrl,
              decoration: const InputDecoration(
                labelText: 'Local Port',
                hintText: 'e.g. 8080',
                helperText: 'Termaxald automatically allocates fallback if busy',
              ),
              keyboardType: TextInputType.number,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.amberAccent.shade700),
            icon: const Icon(Icons.link, size: 16),
            label: const Text('Forward & Copy URL'),
            onPressed: () async {
              final localPort = int.tryParse(localPortCtrl.text.trim()) ?? remotePort;
              Navigator.pop(ctx);

              try {
                final res = await client.createTunnel(
                  host: activeHost,
                  remotePort: remotePort,
                  localPort: localPort,
                  strictPort: false,
                );
                final assignedPort = res['local_port'] ?? localPort;
                final url = 'http://localhost:$assignedPort';
                await Clipboard.setData(ClipboardData(text: url));

                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Tunnel active on port $assignedPort! Copied $url to clipboard.'),
                      backgroundColor: Colors.green.shade800,
                    ),
                  );
                }
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Failed to forward port: $e'),
                      backgroundColor: Colors.red.shade800,
                    ),
                  );
                }
              }
            },
          ),
        ],
      ),
    );
  }

  void _showUrlActionSheet(BuildContext context, DetectedEntity entity) {
    showModalBottomSheet(
      context: context,
      backgroundColor: TermaxalColors.dialog,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.link, color: Colors.cyanAccent),
              title: Text(entity.value, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
              subtitle: const Text('Detected web endpoint', style: TextStyle(fontSize: 11)),
            ),
            const Divider(color: Colors.white10),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy URL to Clipboard'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: entity.value));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('URL copied to clipboard')),
                );
              },
            ),
            if (entity.port != null)
              ListTile(
                leading: const Icon(Icons.bolt, color: Colors.amberAccent),
                title: Text('Forward Port :${entity.port} via Daemon'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showQuickTunnelDialog(context, entity.port!);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _showFilePathActionSheet(BuildContext context, String path) {
    showModalBottomSheet(
      context: context,
      backgroundColor: TermaxalColors.dialog,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.description, color: Colors.lightGreenAccent),
              title: Text(path, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
              subtitle: const Text('Remote file path', style: TextStyle(fontSize: 11)),
            ),
            const Divider(color: Colors.white10),
            ListTile(
              leading: const Icon(Icons.folder_open, color: Colors.cyanAccent),
              title: const Text('Reveal in SFTP Drawer'),
              onTap: () {
                Navigator.pop(ctx);
                onRevealPathInSftp(path);
              },
            ),
            ListTile(
              leading: const Icon(Icons.input, color: Colors.amberAccent),
              title: const Text('Insert Path to Terminal'),
              onTap: () {
                Navigator.pop(ctx);
                onInsertToTerminal(' "$path" ');
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy Path'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: path));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Path copied to clipboard')),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showIpActionSheet(BuildContext context, String ip) {
    showModalBottomSheet(
      context: context,
      backgroundColor: TermaxalColors.dialog,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.lan, color: Colors.lightBlueAccent),
              title: Text(ip, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
              subtitle: const Text('Remote IP address', style: TextStyle(fontSize: 11)),
            ),
            const Divider(color: Colors.white10),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy IP to Clipboard'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: ip));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('IP copied to clipboard')),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.terminal, color: Colors.cyanAccent),
              title: Text('Insert "ssh $ip" into Shell'),
              onTap: () {
                Navigator.pop(ctx);
                onInsertToTerminal('ssh $ip');
              },
            ),
          ],
        ),
      ),
    );
  }
}
