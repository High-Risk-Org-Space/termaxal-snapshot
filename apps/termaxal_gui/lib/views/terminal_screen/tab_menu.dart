part of '../terminal_screen.dart';

mixin _TerminalScreenTabMenu on State<TerminalScreen> {
  List<TerminalTab> get _tabs;
  void _disconnectTab(int index);
  void _confirmCloseTab(int index);

  void _showTabMenu(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];

    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF161B24),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit, color: Colors.cyanAccent),
              title: const Text('Rename Tab'),
              subtitle: Text(tab.title),
              onTap: () {
                Navigator.pop(ctx);
                _renameTab(index);
              },
            ),
            ListTile(
              leading: const Icon(Icons.link_off, color: Colors.amberAccent),
              title: const Text('Disconnect Tab (Keep Running)'),
              subtitle: const Text('Closes tab view. Shell stays alive in background daemon.'),
              onTap: () {
                Navigator.pop(ctx);
                _disconnectTab(index);
              },
            ),
            ListTile(
              leading: const Icon(Icons.stop_circle_outlined, color: Colors.redAccent),
              title: const Text('Terminate Process (Kill)', style: TextStyle(color: Colors.redAccent)),
              subtitle: const Text('Kills shell process and child commands immediately.'),
              onTap: () {
                Navigator.pop(ctx);
                _confirmCloseTab(index);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _renameTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    final ctrl = TextEditingController(text: tab.title);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Row(
          children: [
            Icon(Icons.edit, size: 18, color: Colors.cyanAccent),
            SizedBox(width: 8),
            Text('Rename Terminal Tab'),
          ],
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Tab Label',
            hintText: 'e.g. API Server, PostgreSQL, Dev Shell',
          ),
          onSubmitted: (val) {
            final t = val.trim();
            setState(() {
              tab.customTitle = t.isEmpty ? null : t;
            });
            Navigator.pop(ctx);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final t = ctrl.text.trim();
              setState(() {
                tab.customTitle = t.isEmpty ? null : t;
              });
              Navigator.pop(ctx);
            },
            child: const Text('Rename'),
          ),
        ],
      ),
    );
  }
}
