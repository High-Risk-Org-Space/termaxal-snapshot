import 'package:flutter/material.dart';
import '../services/ipc_client.dart';
import '../theme/tokens.dart';
import 'file_browser.dart';
import 'transfer_panel.dart';

/// Full-page SFTP file manager: pick a host, then browse it with [FileBrowser].
class SftpView extends StatefulWidget {
  final TermaxalClient client;

  const SftpView({super.key, required this.client});

  @override
  State<SftpView> createState() => _SftpViewState();
}

class _SftpViewState extends State<SftpView> {
  final TextEditingController _hostCtrl = TextEditingController();
  String? _host;
  String _path = '.';

  @override
  void dispose() {
    _hostCtrl.dispose();
    super.dispose();
  }

  void _browse() {
    final host = _hostCtrl.text.trim();
    if (host.isEmpty) return;
    setState(() {
      _host = host;
      _path = '.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    return Scaffold(
      backgroundColor: const Color(0xFF0F131A),
      appBar: AppBar(
        title: const Text('SFTP Remote File Browser'),
        backgroundColor: TermaxalColors.surfaceBar,
        elevation: 0,
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Connection bar
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: TermaxalSpacing.xl,
              vertical: TermaxalSpacing.lg,
            ),
            color: TermaxalColors.surface,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _hostCtrl,
                    style: TextStyle(fontSize: fs),
                    decoration: const InputDecoration(
                      labelText: 'Remote Host',
                      hintText: 'e.g. user@remote.server.com or alias',
                      isDense: true,
                    ),
                    onSubmitted: (_) => _browse(),
                  ),
                ),
                const SizedBox(width: TermaxalSpacing.lg),
                FilledButton.icon(
                  icon: const Icon(Icons.login),
                  label: const Text('Browse'),
                  onPressed: _browse,
                ),
              ],
            ),
          ),
          Expanded(
            child: _host == null
                ? Column(
                    children: [
                      Expanded(
                        child: Center(
                          child: Text(
                            'Enter a remote host above to explore files.',
                            style: TextStyle(color: Colors.white38, fontSize: fs),
                          ),
                        ),
                      ),
                      const TransferPanel(),
                    ],
                  )
                : FileBrowser(
                    key: ValueKey(_host),
                    client: widget.client,
                    host: _host!,
                    path: _path,
                    onPathChanged: (p) => _path = p,
                  ),
          ),
        ],
      ),
    );
  }
}
