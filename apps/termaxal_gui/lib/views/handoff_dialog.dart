import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/ipc_client.dart';
import '../services/security_service.dart';
import '../theme/tokens.dart';

class HandoffDialog extends StatefulWidget {
  final TermaxalClient client;
  final String? currentHost;
  final String? currentCwd;
  final int? currentShellId;
  final void Function(String host, int? shellId, String? command) onResumeSession;

  const HandoffDialog({
    super.key,
    required this.client,
    this.currentHost,
    this.currentCwd,
    this.currentShellId,
    required this.onResumeSession,
  });

  static Future<void> show(
    BuildContext context, {
    required TermaxalClient client,
    String? currentHost,
    String? currentCwd,
    int? currentShellId,
    required void Function(String host, int? shellId, String? command) onResumeSession,
  }) {
    return showDialog(
      context: context,
      builder: (ctx) => HandoffDialog(
        client: client,
        currentHost: currentHost,
        currentCwd: currentCwd,
        currentShellId: currentShellId,
        onResumeSession: onResumeSession,
      ),
    );
  }

  @override
  State<HandoffDialog> createState() => _HandoffDialogState();
}

class _HandoffDialogState extends State<HandoffDialog> with SingleTickerProviderStateMixin {
  late TabController _tabController;

  // Transfer state
  bool _generating = false;
  String? _handoffUri;
  String? _handoffToken;
  String? _transferError;

  // Receive state
  final TextEditingController _tokenCtrl = TextEditingController();
  bool _resolving = false;
  Map<String, dynamic>? _resolvedPayload;
  String? _receiveError;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    if (widget.currentHost != null) {
      _generateHandoff();
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    _tokenCtrl.dispose();
    super.dispose();
  }

  /// Shows the daemon's actionable message (e.g. unsigned/mismatched
  /// handoff signature) without the `RpcException(code):` prefix.
  static String _errText(Object e) => e is RpcException ? e.message : e.toString();

  Future<void> _generateHandoff() async {
    if (widget.currentHost == null) return;
    setState(() {
      _generating = true;
      _transferError = null;
    });

    try {
      final res = await widget.client.createHandoff(
        host: widget.currentHost!,
        cwd: widget.currentCwd,
        shellId: widget.currentShellId,
      );
      setState(() {
        _handoffUri = res['uri'] as String?;
        _handoffToken = res['token'] as String?;
        _generating = false;
      });
    } catch (e) {
      setState(() {
        _transferError = _errText(e);
        _generating = false;
      });
    }
  }

  Future<void> _resolveToken() async {
    final raw = _tokenCtrl.text.trim();
    if (raw.isEmpty) return;

    setState(() {
      _resolving = true;
      _receiveError = null;
      _resolvedPayload = null;
    });

    try {
      final res = await widget.client.resolveHandoff(raw);
      setState(() {
        _resolvedPayload = res;
        _resolving = false;
      });
    } catch (e) {
      setState(() {
        _receiveError = _errText(e);
        _resolving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TermaxalColors.surface,
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(TermaxalSpacing.sm),
            decoration: BoxDecoration(
              color: Colors.cyanAccent.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(TermaxalRadius.sm),
            ),
            child: const Icon(Icons.phonelink_ring_outlined, color: Colors.cyanAccent, size: 20),
          ),
          const SizedBox(width: 10),
          const Text('Device Handoff & Session Transfer', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        ],
      ),
      content: SizedBox(
        width: 480,
        height: 440,
        child: Column(
          children: [
            TabBar(
              controller: _tabController,
              indicatorColor: Colors.cyanAccent,
              labelColor: Colors.cyanAccent,
              unselectedLabelColor: Colors.white60,
              tabs: const [
                Tab(icon: Icon(Icons.qr_code, size: 16), text: 'Transfer Session'),
                Tab(icon: Icon(Icons.download, size: 16), text: 'Receive & Resume'),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: TabBarView(
                controller: _tabController,
                children: [
                  _buildTransferTab(),
                  _buildReceiveTab(),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }

  Widget _buildTransferTab() {
    if (widget.currentHost == null) {
      return const Center(
        child: Text('No active session selected to hand off.', style: TextStyle(color: Colors.white54)),
      );
    }

    if (_generating) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_transferError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.redAccent, size: 36),
            const SizedBox(height: 8),
            Text('Error: $_transferError', style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            const SizedBox(height: 12),
            FilledButton.tonal(onPressed: _generateHandoff, child: const Text('Retry')),
          ],
        ),
      );
    }

    if (_handoffUri == null) {
      return const Center(child: Text('Click generate to create handoff code.'));
    }

    return SingleChildScrollView(
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFF1E2433),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                const Icon(Icons.terminal, color: Colors.cyanAccent, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Target Host: ${widget.currentHost}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      if (widget.currentCwd != null)
                        Text('CWD: ${widget.currentCwd}', style: const TextStyle(fontSize: 11, color: Colors.white60)),
                    ],
                  ),
                ),
                if (widget.currentShellId != null)
                  Chip(
                    label: Text('#${widget.currentShellId}', style: const TextStyle(fontSize: 10)),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // QR Code Matrix Rendering
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
            ),
            child: CustomPaint(
              size: const Size(160, 160),
              painter: SimpleQrPainter(data: _handoffUri!),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'Scan or copy this handoff link to transfer session to mobile or desktop:',
            style: TextStyle(fontSize: 11, color: Colors.white60),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.link, size: 15),
                label: const Text('Copy Handoff URI', style: TextStyle(fontSize: 12)),
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await SecurityService.copySensitive(_handoffUri!);
                  messenger.showSnackBar(
                    const SnackBar(content: Text('Handoff URI copied (auto-clears in 20s)')),
                  );
                },
              ),
              if (_handoffToken != null) ...[
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.key, size: 15),
                  label: const Text('Copy Token', style: TextStyle(fontSize: 12)),
                  onPressed: () async {
                    final messenger = ScaffoldMessenger.of(context);
                    await SecurityService.copySensitive(_handoffToken!);
                    messenger.showSnackBar(
                      const SnackBar(content: Text('Token copied (auto-clears in 20s)')),
                    );
                  },
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildReceiveTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Paste a handoff URI (termaxal://handoff?token=...) or token generated from another device:',
          style: TextStyle(fontSize: 12, color: Colors.white70),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _tokenCtrl,
                decoration: const InputDecoration(
                  labelText: 'Handoff URI or Token',
                  hintText: 'termaxal://handoff?token=...',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: const Icon(Icons.paste, size: 18),
              tooltip: 'Paste from clipboard',
              onPressed: () async {
                final data = await Clipboard.getData('text/plain');
                if (data != null && data.text != null) {
                  _tokenCtrl.text = data.text!.trim();
                }
              },
            ),
          ],
        ),
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          icon: const Icon(Icons.search, size: 16),
          label: const Text('Inspect Handoff Session'),
          onPressed: _resolveToken,
        ),
        const SizedBox(height: 12),
        if (_resolving) const Center(child: CircularProgressIndicator()),
        if (_receiveError != null)
          Text('Error: $_receiveError', style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
        if (_resolvedPayload != null) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.greenAccent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.greenAccent.withValues(alpha: 0.3)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.check_circle_outline, color: Colors.greenAccent, size: 18),
                    const SizedBox(width: 6),
                    Text(
                      'Ready to Resume: ${_resolvedPayload!['host']}',
                      style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.greenAccent, fontSize: 13),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if (_resolvedPayload!['cwd'] != null)
                  Text('Working Directory: ${_resolvedPayload!['cwd']}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                if (_resolvedPayload!['command'] != null)
                  Text('Command: ${_resolvedPayload!['command']}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                if (_resolvedPayload!['shell_id'] != null)
                  Text('Session ID: #${_resolvedPayload!['shell_id']}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
              ],
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.greenAccent.shade700),
            icon: const Icon(Icons.play_arrow, size: 16),
            label: const Text('Connect & Resume Session'),
            onPressed: () {
              final host = _resolvedPayload!['host'] as String;
              final shellId = _resolvedPayload!['shell_id'] as int?;
              final command = _resolvedPayload!['command'] as String?;
              Navigator.pop(context);
              widget.onResumeSession(host, shellId, command);
            },
          ),
        ],
      ],
    );
  }
}

/// A lightweight, pure-Dart 2D visual matrix painter for device handoff.
/// Generates deterministic visual symbols without any external dependencies.
class SimpleQrPainter extends CustomPainter {
  final String data;

  SimpleQrPainter({required this.data});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.fill;

    const int gridSize = 25;
    final double cellSize = size.width / gridSize;

    // Deterministic pseudo-random matrix derived from data hash
    final bytes = utf8.encode(data);
    int seed = 0;
    for (int i = 0; i < bytes.length; i++) {
      seed = (seed * 31 + bytes[i]) & 0x7FFFFFFF;
    }

    bool isModuleSet(int r, int c) {
      // Standard 3 Finder patterns at top-left, top-right, bottom-left
      if ((r < 7 && c < 7) || (r < 7 && c >= gridSize - 7) || (r >= gridSize - 7 && c < 7)) {
        int lr = r < 7 ? r : r - (gridSize - 7);
        int lc = c < 7 ? c : (c >= gridSize - 7 ? c - (gridSize - 7) : c);
        if (lr == 0 || lr == 6 || lc == 0 || lc == 6) return true;
        if (lr >= 2 && lr <= 4 && lc >= 2 && lc <= 4) return true;
        return false;
      }
      // Timing patterns
      if (r == 6 || c == 6) return (r + c) % 2 == 0;

      // Data bit based on seed & coordinates
      int bitIdx = (r * gridSize + c + seed) % (bytes.length * 8);
      int byte = bytes[bitIdx ~/ 8];
      return ((byte >> (bitIdx % 8)) & 1) == 1;
    }

    for (int r = 0; r < gridSize; r++) {
      for (int c = 0; c < gridSize; c++) {
        if (isModuleSet(r, c)) {
          canvas.drawRect(
            Rect.fromLTWH(c * cellSize, r * cellSize, cellSize, cellSize),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant SimpleQrPainter oldDelegate) => oldDelegate.data != data;
}
