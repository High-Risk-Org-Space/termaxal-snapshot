import 'package:flutter/material.dart';
import '../models/models.dart';
import '../services/ipc_client.dart';
import '../services/results_cache_service.dart';
import '../theme/tokens.dart';
import 'diagnostic_dialog.dart';
import 'setup_key_dialog.dart';
import 'terminal_screen.dart';
import 'transfer_panel.dart' show minFont;

class ShellsView extends StatefulWidget {
  final TermaxalClient client;
  final ValueChanged<bool>? onActiveTerminalChanged;
  final void Function(String host)? onOpenHostSftp;
  final void Function(String host)? onOpenHostTunnels;

  const ShellsView({
    super.key,
    required this.client,
    this.onActiveTerminalChanged,
    this.onOpenHostSftp,
    this.onOpenHostTunnels,
  });

  @override
  State<ShellsView> createState() => _ShellsViewState();
}

class _ShellsViewState extends State<ShellsView> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  List<ShellInfo> _shells = [];
  ProbeScanResult? _probeResult;
  bool _isLoading = false;
  bool _probing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Persist and reuse probe results across tab switches until next probe
    _probeResult = ResultsCacheService.probeResult;
    _load();
    if (_probeResult == null) {
      _runProbe();
    }
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final list = await widget.client.listShells();
      setState(() {
        _shells = list;
        _isLoading = false;
      });
    } catch (e) {
      setState(() {
        _error = e.toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _runProbe() async {
    setState(() {
      _probing = true;
    });
    try {
      final res = await widget.client.runProbeScan(timeoutMs: 400);
      if (!mounted) return;
      ResultsCacheService.setProbeResult(res);
      setState(() {
        _probeResult = res;
        _probing = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _probing = false;
      });
    }
  }

  Future<void> _openTerminalScreen({required int shellId, required String host}) async {
    final isCompact = MediaQuery.sizeOf(context).width < TermaxalBreakpoints.compact;
    if (isCompact) {
      widget.onActiveTerminalChanged?.call(true);
    }
    try {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (routeCtx) => TerminalScreen(
            client: widget.client,
            initialShellId: shellId,
            initialHost: host,
            onActiveTerminalChanged: widget.onActiveTerminalChanged,
            onOpenHostSftp: widget.onOpenHostSftp == null
                ? null
                : (h) {
                    if (Navigator.of(routeCtx).canPop()) {
                      Navigator.of(routeCtx).pop();
                    }
                    widget.onOpenHostSftp?.call(h);
                  },
            onOpenHostTunnels: widget.onOpenHostTunnels == null
                ? null
                : (h) {
                    if (Navigator.of(routeCtx).canPop()) {
                      Navigator.of(routeCtx).pop();
                    }
                    widget.onOpenHostTunnels?.call(h);
                  },
          ),
        ),
      );
    } finally {
      widget.onActiveTerminalChanged?.call(false);
    }
  }

  Future<void> _connectToTarget(String host, int port) async {
    try {
      final screenWidth = MediaQuery.of(context).size.width;
      final screenHeight = MediaQuery.of(context).size.height;
      final cols = (screenWidth / 8.5).floor().clamp(80, 260);
      final rows = (screenHeight / 18.0).floor().clamp(24, 80);
      // Carry a non-default port through (it used to be silently dropped).
      final bare = host.contains('@') ? host.substring(host.lastIndexOf('@') + 1) : host;
      final colons = ':'.allMatches(bare).length;
      final dest = (port == 22 || bare.startsWith('[') || colons == 1)
          ? host
          : (colons > 1 ? host.replaceFirst(bare, '[$bare]:$port') : '$host:$port');
      final res = await runWithAuthPrompts(
        context,
        client: widget.client,
        host: dest,
        action: (opts) => widget.client.openShell(
          host: dest,
          cols: cols,
          rows: rows,
          identity: opts.identity,
          trustHostKey: opts.trustHostKey,
          keyPassphrase: opts.keyPassphrase,
        ),
      );
      if (res == null || !mounted) return;
      final newId = res['shell_id'] as int? ?? 0;
      if (!mounted) return;
      await _openTerminalScreen(shellId: newId, host: host);
    } catch (e, st) {
      if (!mounted) return;
      // Probe the failure for real (DNS/TCP/banner/host key/per-username auth)
      // instead of showing generic advice.
      Map<String, dynamic>? diag;
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(const SnackBar(
        content: Text('Connection failed - diagnosing...'),
        duration: Duration(seconds: 30),
      ));
      try {
        diag = await widget.client
            .diagnoseConnect(host: host, port: port == 22 ? null : port)
            .timeout(const Duration(seconds: 90));
      } catch (_) {}
      messenger.hideCurrentSnackBar();
      if (!mounted) return;

      final fallback = [
        'Verify that the host ($host) is reachable (e.g. check Tailscale or network routing).',
        'Ensure the SSH port is correct and accepting incoming connections.',
        'Verify your authentication credentials / keys stored in the Vault.',
        'Inspect server SSH logs for authentication rejection.',
        '(Automatic diagnosis could not run - is the daemon up to date?)',
      ];
      final directions = diag == null
          ? fallback
          : ((diag['directions'] as List?)?.map((x) => x.toString()).toList() ?? fallback);
      final workingUser = diag?['working_user'] as String?;
      final context_ = <String, dynamic>{
        'Host': host,
        if (diag != null) ...{
          'Resolved username': '${diag['resolved_user']} (source: ${diag['user_source']})',
          'Target': '${diag['host']}:${diag['port']}',
          'Root cause': diag['root_cause'],
          'Recommended action': diag['recommendation'],
        },
      };
      DiagnosticDialog.show(
        context,
        operation: 'Connect to SSH Shell ($host)',
        error: e,
        stackTrace: st,
        advice: diag?['recommendation'] as String?,
        directions: directions,
        contextData: context_,
        retryLabel: workingUser != null ? 'Connect as $workingUser' : null,
        onRetry: workingUser != null
            ? () => _connectToTarget('$workingUser@$host', port)
            : null,
      );
    }
  }

  Future<void> _launchLocalShell() async {
    try {
      // Follow the existing local session (e.g. a physical terminal) rather than
      // spawning another one on every launch.
      final newId = await widget.client.reuseOrOpenLocalShell();
      if (!mounted) return;
      await _openTerminalScreen(shellId: newId, host: 'local');
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to launch local shell: $e')),
      );
    }
  }

  Future<void> _kill(int id) async {
    try {
      await widget.client.killShell(id);
      _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to terminate shell: $e')),
      );
    }
  }

  void _confirmTerminateSession(ShellInfo s) {
    final isLocal = s.host == 'local';
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 24),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Terminate Session #${s.id} (${s.host})?',
                style: const TextStyle(fontSize: 16),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Are you sure you want to forcibly terminate this ${isLocal ? "local" : "remote"} shell process?',
              style: const TextStyle(fontSize: 13, color: Colors.white),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.redAccent.withValues(alpha: 0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
                      const SizedBox(width: 6),
                      Text(
                        isLocal ? 'Local Workstation PTY (\$SHELL)' : 'Remote SSH Shell (${s.host})',
                        style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.redAccent, fontSize: 12),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    isLocal
                        ? 'Terminating sends SIGHUP/SIGKILL to destroy this shell process and all active child jobs (e.g. servers, compilers, build tasks). Unsaved progress will be lost.'
                        : 'Terminating closes the SSH channel on ${s.host} and kills running remote jobs.',
                    style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.cyanAccent.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.2)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.info_outline, size: 16, color: Colors.cyanAccent),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Disconnect vs. Terminate: If you only want to leave this session running in the background, you do NOT need to terminate it. It stays running in termaxald until you explicitly terminate.',
                      style: TextStyle(fontSize: 11, color: Colors.white70),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.tonalIcon(
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('Attach / View Instead'),
            onPressed: () {
              Navigator.pop(ctx);
              _openTerminalScreen(shellId: s.id, host: s.host);
            },
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent.shade700),
            onPressed: () async {
              Navigator.pop(ctx);
              await _kill(s.id);
            },
            child: const Text('Terminate Process'),
          ),
        ],
      ),
    );
  }

  void _showNewShellDialog() {
    final hostCtrl = TextEditingController();
    final cmdCtrl = TextEditingController();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Text('Open Persistent Shell Session'),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: hostCtrl,
                decoration: const InputDecoration(
                  labelText: 'SSH Target',
                  hintText: 'e.g. user@host or alias from ~/.ssh/config',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: cmdCtrl,
                decoration: const InputDecoration(
                  labelText: 'Optional Command',
                  hintText: 'defaults to login shell (bash/zsh)',
                ),
              ),
              FutureBuilder<DesktopScanReport>(
                future: widget.client.importScanDesktop(),
                builder: (context, snapshot) {
                  final hosts = snapshot.data?.hosts ?? [];
                  if (hosts.isNotEmpty) {
                    return Padding(
                      padding: const EdgeInsets.only(top: 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Discovered Custom SSH Names (~/.ssh/config):',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white70),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: hosts.map((h) => ActionChip(
                              backgroundColor: TermaxalColors.surfaceBar,
                              avatar: const Icon(Icons.terminal, size: 12, color: TermaxalColors.signature),
                              label: Text(h.alias, style: const TextStyle(fontSize: 11, color: Colors.white)),
                              onPressed: () {
                                hostCtrl.text = h.alias;
                              },
                            )).toList(),
                          ),
                        ],
                      ),
                    );
                  }
                  return const SizedBox.shrink();
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              final rawHost = hostCtrl.text.trim();
              if (rawHost.isEmpty) return;
              final cmd = cmdCtrl.text.trim();

              Navigator.pop(ctx);
              try {
                String connectHost = rawHost;
                String? identity;
                if (rawHost.startsWith('ssh://')) {
                  final parsed = await widget.client.importParse(
                    rawHost,
                    format: 'uri',
                    sourceName: 'shell-connect',
                  );
                  if (parsed.hosts.isNotEmpty) {
                    final h = parsed.hosts.first;
                    try {
                      final vs = await widget.client.getVaultStatus();
                      if (vs.unlocked) {
                        await widget.client.importCommit(
                          hosts: [h],
                          toVault: true,
                          toSshConfig: false,
                        );
                      }
                    } catch (_) {}
                    connectHost = '${h.user != null && h.user!.isNotEmpty ? '${h.user}@' : ''}${h.hostname}:${h.port}';
                    identity = h.identityFile;
                  }
                }
                if (!mounted) return;
                final screenWidth = MediaQuery.of(context).size.width;
                final screenHeight = MediaQuery.of(context).size.height;
                final cols = (screenWidth / 8.5).floor().clamp(80, 260);
                final rows = (screenHeight / 18.0).floor().clamp(24, 80);
                await widget.client.openShell(
                  host: connectHost,
                  command: cmd.isEmpty ? null : cmd,
                  cols: cols,
                  rows: rows,
                  identity: identity,
                );
                _load();
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Error: $e')),
                );
              }
            },
            child: const Text('Open Shell'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Scaffold(
      backgroundColor: const Color(0xFF0F131A),
      appBar: AppBar(
        title: const Text('Persistent Shell Sessions (tmux-lite)'),
        backgroundColor: TermaxalColors.surfaceBar,
        elevation: 0,
        actions: [
          IconButton(
            icon: _probing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.cyanAccent),
                  )
                : const Icon(Icons.radar, color: Colors.cyanAccent),
            tooltip: 'Probe Network for Open SSH Servers & VPNs',
            onPressed: _probing ? null : _runProbe,
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () {
              _load();
              _runProbe();
            },
            tooltip: 'Refresh',
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            icon: const Icon(Icons.terminal),
            label: const Text('New Session'),
            onPressed: _showNewShellDialog,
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
              : ListView(
                  padding: TermaxalSpacing.pagePadding,
                  children: [
                    // Network Interfaces & Discovered Targets Probing Card
                    if (_probeResult != null) ...[
                      Card(
                        color: const Color(0xFF131822),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(color: Colors.blueGrey.shade800),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.hub_outlined, color: Colors.cyanAccent, size: 18),
                                  const SizedBox(width: 8),
                                  const Text(
                                    'Detected Interfaces & VPNs',
                                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                                  ),
                                  const Spacer(),
                                  if (_probing)
                                    const Text('Scanning...', style: TextStyle(fontSize: 11, color: Colors.cyanAccent))
                                  else
                                    Text(
                                      '${_probeResult!.interfaces.length} interfaces • ${_probeResult!.discoveredTargets.length} open SSH',
                                      style: const TextStyle(fontSize: 11, color: Colors.white54),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: _probeResult!.interfaces.map((iface) {
                                  Color badgeColor = Colors.blueGrey;
                                  if (iface.kind == 'tailscale') badgeColor = Colors.indigoAccent;
                                  if (iface.kind == 'netbird') badgeColor = Colors.orangeAccent;
                                  if (iface.kind == 'wireguard') badgeColor = Colors.purpleAccent;
                                  if (iface.kind == 'lan') badgeColor = Colors.tealAccent;
                                  if (iface.kind == 'bridge') badgeColor = Colors.blueAccent;

                                  final ips = iface.ips.isEmpty ? '' : ' (${iface.ips.first})';
                                  return Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: badgeColor.withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(color: badgeColor.withValues(alpha: 0.4)),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          iface.kind == 'tailscale' || iface.kind == 'netbird' || iface.kind == 'wireguard'
                                              ? Icons.vpn_lock
                                              : Icons.lan,
                                          size: 12,
                                          color: badgeColor,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          '${iface.name}$ips',
                                          style: TextStyle(fontSize: 11, color: badgeColor, fontWeight: FontWeight.w600),
                                        ),
                                      ],
                                    ),
                                  );
                                }).toList(),
                              ),
                              if (_probeResult!.discoveredTargets.isNotEmpty) ...[
                                const SizedBox(height: 14),
                                const Text(
                                  'Discovered SSH Servers (1-Click Connect):',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Colors.white70),
                                ),
                                const SizedBox(height: 8),
                                ...(_probeResult!.discoveredTargets.map((target) {
                                  return Container(
                                    margin: const EdgeInsets.only(bottom: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF1B2230),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Row(
                                      children: [
                                        const Icon(Icons.login, size: 16, color: Colors.cyanAccent),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '${target.host}:${target.port} (${target.aliasSuggestion})',
                                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                                              ),
                                              Text(
                                                'Type: ${target.networkKind.toUpperCase()} • Latency: ${target.latencyMs}ms • ${target.banner ?? "SSH"}',
                                                style: const TextStyle(fontSize: 11, color: Colors.white54),
                                              ),
                                            ],
                                          ),
                                        ),
                                        FilledButton.tonal(
                                          style: FilledButton.styleFrom(
                                            visualDensity: VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                          ),
                                          onPressed: () => _connectToTarget(target.host, target.port),
                                          child: const Text('Connect Shell', style: TextStyle(fontSize: 11)),
                                        ),
                                      ],
                                    ),
                                  );
                                })),
                              ],
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],

                    // Session Architecture & Control Guide Banner: Disconnect vs. Terminate
                    Container(
                      margin: const EdgeInsets.only(bottom: 16),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF141A26),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.blueGrey.shade800),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Icon(Icons.info_outline, size: 20, color: Colors.cyanAccent),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Session Architecture: Disconnect vs. Terminate',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                                ),
                                const SizedBox(height: 4),
                                RichText(
                                  text: const TextSpan(
                                    style: TextStyle(fontSize: 11, color: Colors.white70, height: 1.4),
                                    children: [
                                      TextSpan(
                                        text: '• Disconnect / Detach: ',
                                        style: TextStyle(fontWeight: FontWeight.bold, color: Colors.cyanAccent),
                                      ),
                                      TextSpan(
                                        text: 'Closing or disconnecting a tab detaches your view but keeps the shell process, local background tasks, compilers, and remote connections alive in the background daemon (termaxald).\n',
                                      ),
                                      TextSpan(
                                        text: '• Terminate Process: ',
                                        style: TextStyle(fontWeight: FontWeight.bold, color: Colors.redAccent),
                                      ),
                                      TextSpan(
                                        text: 'Permanently sends a kill signal (SIGHUP/SIGKILL) to stop the shell and all running child jobs.',
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),

                    if (_shells.isEmpty)
                      Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 520),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24.0),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.terminal, size: 56, color: Colors.blueGrey.shade700),
                                const SizedBox(height: 16),
                                const Text(
                                  'No Active Shell Sessions',
                                  style: TextStyle(fontSize: 18, color: Colors.white70, fontWeight: FontWeight.bold),
                                ),
                                const SizedBox(height: 8),
                                const Text(
                                  'Persistent sessions remain multiplexed inside termaxald even across network disconnects.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: Colors.white38, fontSize: 13),
                                ),
                                const SizedBox(height: 20),
                                Wrap(
                                  spacing: 12,
                                  runSpacing: 10,
                                  alignment: WrapAlignment.center,
                                  children: [
                                    FilledButton.icon(
                                      icon: const Icon(Icons.computer),
                                      label: const Text('Launch Local Shell'),
                                      style: FilledButton.styleFrom(
                                        backgroundColor: Colors.tealAccent.shade700,
                                        foregroundColor: Colors.black,
                                      ),
                                      onPressed: _launchLocalShell,
                                    ),
                                    FilledButton.tonalIcon(
                                      icon: const Icon(Icons.add),
                                      label: const Text('Connect Remote Host'),
                                      onPressed: _showNewShellDialog,
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      )
                    else
                      ..._shells.map((s) {
                        final isLocal = s.host == 'local';
                        final isCompact = MediaQuery.sizeOf(context).width < TermaxalBreakpoints.compact;
                        final fs = minFont(context);
                        final shellActions = <Widget>[
                          Tooltip(
                            message: 'Attach terminal view to this running session',
                            child: FilledButton.tonalIcon(
                              icon: const Icon(Icons.open_in_new, size: 16),
                              label: Text('Attach', style: TextStyle(fontSize: fs)),
                              onPressed: () => _openTerminalScreen(shellId: s.id, host: s.host),
                            ),
                          ),
                          if (!isLocal && widget.onOpenHostSftp != null)
                            Tooltip(
                              message: 'Open SFTP for ${s.host}',
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  side: const BorderSide(color: TermaxalColors.signature),
                                  foregroundColor: TermaxalColors.signature,
                                  visualDensity: VisualDensity.compact,
                                ),
                                icon: const Icon(Icons.folder_shared_outlined, size: 16),
                                label: Text('SFTP', style: TextStyle(fontSize: fs)),
                                onPressed: () => widget.onOpenHostSftp?.call(s.host),
                              ),
                            ),
                          if (!isLocal && widget.onOpenHostTunnels != null)
                            Tooltip(
                              message: 'Open Tunnels for ${s.host}',
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  side: const BorderSide(color: TermaxalColors.signature),
                                  foregroundColor: TermaxalColors.signature,
                                  visualDensity: VisualDensity.compact,
                                ),
                                icon: const Icon(Icons.alt_route, size: 16),
                                label: Text('Tunnels', style: TextStyle(fontSize: fs)),
                                onPressed: () => widget.onOpenHostTunnels?.call(s.host),
                              ),
                            ),
                          Tooltip(
                            message: 'Terminate process (sends kill signal)',
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: BorderSide(color: Colors.redAccent.withValues(alpha: 0.4)),
                              ),
                              icon: const Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
                              label: Text('Terminate', style: TextStyle(color: Colors.redAccent, fontSize: fs)),
                              onPressed: () => _confirmTerminateSession(s),
                            ),
                          ),
                        ];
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
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: s.alive
                                            ? (isLocal ? Colors.teal.shade900.withValues(alpha: 0.4) : Colors.blue.shade900.withValues(alpha: 0.4))
                                            : Colors.red.shade900.withValues(alpha: 0.4),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Icon(
                                        isLocal ? Icons.computer : Icons.cloud_outlined,
                                        color: s.alive ? (isLocal ? Colors.tealAccent : Colors.lightBlueAccent) : Colors.redAccent,
                                      ),
                                    ),
                                    const SizedBox(width: 16),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 6,
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            children: [
                                              Text(
                                                s.host,
                                                style: const TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.white,
                                                ),
                                              ),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                decoration: BoxDecoration(
                                                  color: Colors.white10,
                                                  borderRadius: BorderRadius.circular(4),
                                                ),
                                                child: Text('Session #${s.id}', style: const TextStyle(fontSize: 11)),
                                              ),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                decoration: BoxDecoration(
                                                  color: isLocal ? Colors.cyanAccent.withValues(alpha: 0.15) : Colors.blueAccent.withValues(alpha: 0.15),
                                                  borderRadius: BorderRadius.circular(4),
                                                ),
                                                child: Text(
                                                  isLocal ? 'Local PTY (\$SHELL)' : 'Remote SSH',
                                                  style: TextStyle(fontSize: 10, color: isLocal ? Colors.cyanAccent : Colors.lightBlueAccent),
                                                ),
                                              ),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                decoration: BoxDecoration(
                                                  color: s.alive ? Colors.greenAccent.withValues(alpha: 0.15) : Colors.redAccent.withValues(alpha: 0.15),
                                                  borderRadius: BorderRadius.circular(4),
                                                ),
                                                child: Text(
                                                  s.alive ? 'DAEMON ACTIVE' : 'STOPPED',
                                                  style: TextStyle(fontSize: 10, color: s.alive ? Colors.greenAccent : Colors.redAccent, fontWeight: FontWeight.bold),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          Wrap(
                                            spacing: 4,
                                            runSpacing: 4,
                                            children: [
                                              Text(
                                                'Geometry: ${s.cols}x${s.rows} • Uptime: ${formatUptime(s.uptimeSecs)} •',
                                                style: const TextStyle(fontSize: 12, color: Colors.white38),
                                              ),
                                              Text(
                                                s.attachedClients > 0
                                                    ? '${s.attachedClients} client(s) attached'
                                                    : 'Detached (ready to attach)',
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: s.attachedClients > 0 ? Colors.tealAccent : Colors.amberAccent,
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (s.command != null) ...[
                                            const SizedBox(height: 4),
                                            Text('Command: ${s.command}', style: const TextStyle(fontSize: 12, color: Colors.cyanAccent)),
                                          ],
                                        ],
                                      ),
                                    ),
                                    if (!isCompact) ...[
                                      const SizedBox(width: 8),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: shellActions,
                                      ),
                                    ],
                                  ],
                                ),
                                if (isCompact) ...[
                                  const SizedBox(height: 12),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: shellActions,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      }),
                  ],
                ),
    );
  }
}
