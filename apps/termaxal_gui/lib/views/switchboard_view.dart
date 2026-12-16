import 'dart:async';

import 'package:flutter/material.dart';
import '../models/models.dart';
import '../services/ipc_client.dart';
import '../theme/tokens.dart';
import 'diagnostic_dialog.dart';
import 'new_tunnel_dialog.dart';
import 'setup_key_dialog.dart';

class SwitchboardView extends StatefulWidget {
  final TermaxalClient client;
  final VoidCallback onRefresh;

  const SwitchboardView({
    super.key,
    required this.client,
    required this.onRefresh,
  });

  @override
  State<SwitchboardView> createState() => _SwitchboardViewState();
}

/// Interval between background tunnel-list refreshes while visible.
const Duration kSwitchboardPollInterval = Duration(milliseconds: 2500);

class _SwitchboardViewState extends State<SwitchboardView> with WidgetsBindingObserver {
  List<TunnelInfo> _tunnels = [];
  bool _isLoading = false;
  String? _error;
  Timer? _pollTimer;
  bool _fetchInFlight = false;
  bool _appResumed = true;
  bool _tabVisible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Hidden IndexedStack children get TickerMode disabled.
    _tabVisible = TickerMode.valuesOf(context).enabled;
    _syncPolling();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    _syncPolling();
  }

  void _syncPolling() {
    final shouldPoll = _tabVisible && _appResumed && mounted;
    if (!shouldPoll) {
      _pollTimer?.cancel();
      _pollTimer = null;
    } else if (_pollTimer == null) {
      _pollTimer = Timer.periodic(kSwitchboardPollInterval, (_) => _poll());
      _poll();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pollTimer?.cancel();
    _pollTimer = null;
    super.dispose();
  }

  /// Silent refresh: no spinner, keeps the current list on transient errors.
  Future<void> _poll() async {
    if (_fetchInFlight || _isLoading || !mounted) return;
    _fetchInFlight = true;
    try {
      final list = await widget.client.listTunnels();
      if (!mounted) return;
      setState(() {
        _tunnels = list;
        _error = null;
      });
    } catch (_) {
      // Keep last good data; the manual refresh surfaces errors.
    } finally {
      _fetchInFlight = false;
    }
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final list = await widget.client.listTunnels();
      if (!mounted) return;
      setState(() {
        _tunnels = list;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _isLoading = false;
      });
    }
  }

  /// Closing a tunnel with live connections drops them, so ask first.
  Future<void> _confirmCloseTunnel(TunnelInfo t) async {
    if (t.activeConnections > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Close tunnel ${t.id}?'),
          content: Text('${t.activeConnections} active connection(s) will be dropped.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Close tunnel')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _closeTunnel(t.id);
  }

  Future<void> _closeTunnel(int id) async {
    try {
      await widget.client.tunnelDown(id);
      _load();
      widget.onRefresh();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to close tunnel: $e')),
      );
    }
  }

  void _showNewTunnelDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => NewTunnelDialog(
        title: 'Create Port Forward / Proxy',
        run: (v) async {
          final created = await runWithAuthPrompts(
            context,
            client: widget.client,
            host: v.host,
            action: (opts) => widget.client.tunnelUp(
              host: v.host,
              kind: v.kind,
              remoteHost: v.remoteHost,
              remotePort: v.remotePort,
              localPort: v.localPort,
              identity: opts.identity,
              trustHostKey: opts.trustHostKey,
              keyPassphrase: opts.keyPassphrase,
            ),
          );
          if (created == null) return;
          _load();
          widget.onRefresh();
        },
        onError: (e, st, v) {
          if (!mounted) return;
          DiagnosticDialog.show(
            context,
            operation: 'Create Tunnel / Port Forward (${v.kind})',
            error: e,
            stackTrace: st,
            directions: [
              'Verify the target SSH host (${v.host}) is online and reachable.',
              'Check if local port (${v.localPort}) is already occupied by another process.',
              'Verify remote destination (${v.remoteHost}:${v.remotePort}) is accepting connections.',
              'Check server sshd_config: ensure `AllowTcpForwarding yes` is enabled.',
            ],
            contextData: {
              'Host': v.host,
              'Kind': v.kind,
              'Local Port': v.localPort,
              'Remote': '${v.remoteHost}:${v.remotePort}',
            },
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F131A),
      appBar: AppBar(
        title: const Text('Switchboard Port Router'),
        backgroundColor: TermaxalColors.surfaceBar,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _load,
            tooltip: 'Refresh tunnels',
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            icon: const Icon(Icons.add),
            label: const Text('New Tunnel'),
            onPressed: _showNewTunnelDialog,
          ),
          const SizedBox(width: 16),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline, size: 48, color: Colors.redAccent),
                      const SizedBox(height: 12),
                      Text('Error: $_error'),
                      const SizedBox(height: 12),
                      FilledButton(onPressed: _load, child: const Text('Retry')),
                    ],
                  ),
                )
              : _tunnels.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.alt_route, size: 64, color: Colors.blueGrey.shade700),
                          const SizedBox(height: 16),
                          const Text(
                            'No active tunnels',
                            style: TextStyle(fontSize: 18, color: Colors.white70),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            'Spin up a local port forward, SOCKS5 proxy, or remote listener.',
                            style: TextStyle(color: Colors.white38),
                          ),
                          const SizedBox(height: 20),
                          FilledButton.icon(
                            icon: const Icon(Icons.add),
                            label: const Text('Create Tunnel'),
                            onPressed: _showNewTunnelDialog,
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: TermaxalSpacing.pagePadding,
                      itemCount: _tunnels.length,
                      itemBuilder: (ctx, i) {
                        final t = _tunnels[i];
                        final isCompact = MediaQuery.of(context).size.width < TermaxalBreakpoints.compact;
                        final statsBox = Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: TermaxalSpacing.lg,
                            vertical: TermaxalSpacing.sm,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black26,
                            borderRadius: BorderRadius.circular(TermaxalRadius.sm),
                          ),
                          child: Column(
                            crossAxisAlignment: isCompact ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                            children: [
                              Text('↑ ${formatBytes(t.bytesUp)}', style: const TextStyle(fontSize: 11, color: Colors.cyanAccent)),
                              Text('↓ ${formatBytes(t.bytesDown)}', style: const TextStyle(fontSize: 11, color: Colors.greenAccent)),
                            ],
                          ),
                        );
                        return Card(
                          color: TermaxalColors.surface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(TermaxalRadius.lg),
                            side: BorderSide(color: Colors.blueGrey.shade900),
                          ),
                          margin: const EdgeInsets.only(bottom: TermaxalSpacing.lg),
                          child: Padding(
                            padding: TermaxalSpacing.pagePadding,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(
                                        color: t.kind == TunnelKind.dynamic
                                            ? Colors.purple.shade900.withValues(alpha: 0.4)
                                            : Colors.blue.shade900.withValues(alpha: 0.4),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        t.kindDisplay,
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: t.kind == TunnelKind.dynamic
                                              ? Colors.purpleAccent.shade100
                                              : Colors.blueAccent.shade100,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 14),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 4,
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            children: [
                                              Text(
                                                '${t.bind}:${t.localPort}',
                                                style: const TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.white,
                                                ),
                                              ),
                                              const Icon(Icons.arrow_forward, size: 16, color: Colors.white38),
                                              Text(
                                                t.destinationDisplay,
                                                style: const TextStyle(fontSize: 16, color: Colors.white70),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            'Target: ${t.host} • Leases: ${t.leases} • Connections: ${t.activeConnections} active / ${t.totalConnections} total',
                                            style: const TextStyle(fontSize: 12, color: Colors.white38),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (!isCompact) ...[
                                      const SizedBox(width: 8),
                                      statsBox,
                                    ],
                                    const SizedBox(width: 8),
                                    IconButton(
                                      icon: const Icon(Icons.close, color: Colors.redAccent),
                                      tooltip: 'Close Tunnel',
                                      onPressed: () => _confirmCloseTunnel(t),
                                    ),
                                  ],
                                ),
                                if (isCompact) ...[
                                  const SizedBox(height: 10),
                                  statsBox,
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
    );
  }
}
