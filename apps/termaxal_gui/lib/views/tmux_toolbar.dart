import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/tokens.dart';

class TmuxToolbar extends StatelessWidget {
  final void Function(String input) onSend;
  final VoidCallback onClose;
  final void Function(String sessionName, bool attachExisting) onLaunchTmux;

  const TmuxToolbar({
    super.key,
    required this.onSend,
    required this.onClose,
    required this.onLaunchTmux,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF151C28),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.greenAccent.shade700.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.greenAccent.shade400, width: 1),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.dashboard_customize, size: 13, color: Colors.greenAccent),
                SizedBox(width: 4),
                Text(
                  'TMUX',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.greenAccent),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _buildTmuxBtn('Prefix (^B)', '\x02', tooltip: 'Send Tmux prefix key (Ctrl-B)'),
                  _buildTmuxBtn('Redraw (^L)', '\x0c', color: TermaxalColors.signature, tooltip: 'Redraw clean screen (^L)'),
                  _buildTmuxBtn('Refresh (^Br)', '\x02r', color: Colors.greenAccent.shade100, tooltip: 'Force Tmux refresh-client (^B r)'),
                  _buildTmuxBtn('Scroll Mode', '\x02[', color: Colors.cyanAccent.shade100, tooltip: 'Enter Tmux scroll/copy mode (^B [) - scroll history with arrows/PageUp/PageDown'),
                  _buildTmuxBtn('Paste Tmux', '\x02]', tooltip: 'Paste Tmux buffer (^B ])'),
                  _buildTmuxBtn('Mouse On', '\x02:set -g mouse on\r', tooltip: 'Enable native mouse scrolling & clicking in Tmux'),
                  _buildTmuxBtn('Detach', '\x02d', tooltip: 'Detach session (^B d)'),
                  _buildTmuxBtn('Split |', '\x02%', tooltip: 'Split vertical pane (^B %)'),
                  _buildTmuxBtn('Split —', '\x02"', tooltip: 'Split horizontal pane (^B ")'),
                  _buildTmuxBtn('Next Win', '\x02n', tooltip: 'Next window (^B n)'),
                  _buildTmuxBtn('Prev Win', '\x02p', tooltip: 'Previous window (^B p)'),
                  _buildTmuxBtn('New Win', '\x02c', tooltip: 'Create new window (^B c)'),
                  _buildTmuxBtn('Zoom (z)', '\x02z', tooltip: 'Toggle pane zoom (^B z)'),
                  _buildTmuxBtn('Sessions (s)', '\x02s', tooltip: 'List sessions (^B s)'),
                  _buildTmuxBtn('Close Pane', '\x02x', color: Colors.redAccent.shade100, tooltip: 'Close/terminate active pane (^B x)'),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      side: BorderSide(color: Colors.greenAccent.shade400.withValues(alpha: 0.5)),
                      visualDensity: VisualDensity.compact,
                    ),
                    icon: const Icon(Icons.play_arrow, size: 14, color: Colors.greenAccent),
                    label: const Text('Manage / Attach', style: TextStyle(fontSize: 11, color: Colors.greenAccent)),
                    onPressed: () => _showManageDialog(context),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 16, color: Colors.white54),
            onPressed: onClose,
            tooltip: 'Hide tmux bar',
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  Widget _buildTmuxBtn(String label, String sequence, {String? tooltip, Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Tooltip(
        message: tooltip ?? label,
        child: InkWell(
          onTap: () {
            HapticFeedback.lightImpact();
            onSend(sequence);
          },
          borderRadius: BorderRadius.circular(4),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0xFF1E2838),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.blueGrey.shade800),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: color ?? Colors.white70,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showManageDialog(BuildContext context) {
    final nameCtrl = TextEditingController(text: 'main');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Row(
          children: [
            Icon(Icons.dashboard_customize, color: Colors.greenAccent, size: 20),
            SizedBox(width: 8),
            Text('Tmux Session Management'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Attach to an existing remote tmux session or create a new one. Tmux keeps processes alive in background on the server.',
              style: TextStyle(fontSize: 12, color: Colors.white70),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(
                labelText: 'Session Name',
                hintText: 'e.g. main or dev',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.tonal(
            onPressed: () {
              final name = nameCtrl.text.trim();
              if (name.isEmpty) return;
              Navigator.pop(ctx);
              onLaunchTmux(name, false);
            },
            child: const Text('Create New Session'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.greenAccent.shade700),
            onPressed: () {
              final name = nameCtrl.text.trim();
              if (name.isEmpty) return;
              Navigator.pop(ctx);
              onLaunchTmux(name, true);
            },
            child: const Text('Attach / Resume Session'),
          ),
        ],
      ),
    );
  }
}
