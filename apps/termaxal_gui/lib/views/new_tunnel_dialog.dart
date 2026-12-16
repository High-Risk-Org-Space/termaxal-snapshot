import 'package:flutter/material.dart';

/// Validated values from the New Tunnel form.
class NewTunnelValues {
  final String host;
  final String kind;
  final String remoteHost;
  final int remotePort;
  final int? localPort;

  const NewTunnelValues({
    required this.host,
    required this.kind,
    required this.remoteHost,
    required this.remotePort,
    required this.localPort,
  });
}

/// Pure validators for the New Tunnel form. Return an error message or null.
class NewTunnelValidators {
  static final RegExp _hostChars = RegExp(r'^[A-Za-z0-9._@:\[\]%\-]+$');

  /// SSH target: required, no whitespace, must not start with '-'.
  static String? target(String? v) {
    final s = (v ?? '').trim();
    if (s.isEmpty) return 'SSH target is required';
    if (s.startsWith('-')) return 'SSH target must not start with "-"';
    if (!_hostChars.hasMatch(s)) {
      return 'Use a hostname, IP, user@host or ssh_config alias';
    }
    if (s.endsWith('@') || s.startsWith('@')) return 'Invalid user@host format';
    return null;
  }

  /// Remote host: optional (defaults to localhost), no whitespace.
  static String? remoteHost(String? v) {
    final s = (v ?? '').trim();
    if (s.isEmpty) return null;
    if (s.startsWith('-') || !_hostChars.hasMatch(s) || s.contains('@')) {
      return 'Invalid remote host';
    }
    return null;
  }

  /// Port 1-65535. When [required] is false an empty value is accepted.
  static String? port(String? v, {required bool required}) {
    final s = (v ?? '').trim();
    if (s.isEmpty) return required ? 'Port is required' : null;
    final n = int.tryParse(s);
    if (n == null || !RegExp(r'^\d+$').hasMatch(s)) return 'Port must be a number';
    if (n < 1 || n > 65535) return 'Port must be 1-65535';
    return null;
  }
}

/// New Tunnel form dialog with inline validation and an in-flight state.
///
/// [run] performs the creation; on error the dialog closes and [onError] is
/// invoked so the caller can show diagnostics.
class NewTunnelDialog extends StatefulWidget {
  final String title;
  final String initialHost;
  final Color? submitColor;
  final Color? submitForeground;
  final Future<void> Function(NewTunnelValues values) run;
  final void Function(Object error, StackTrace st, NewTunnelValues values) onError;

  const NewTunnelDialog({
    super.key,
    required this.title,
    required this.run,
    required this.onError,
    this.initialHost = '',
    this.submitColor,
    this.submitForeground,
  });

  @override
  State<NewTunnelDialog> createState() => _NewTunnelDialogState();
}

class _NewTunnelDialogState extends State<NewTunnelDialog> {
  late final TextEditingController _host =
      TextEditingController(text: widget.initialHost);
  final _remoteHost = TextEditingController(text: 'localhost');
  final _remotePort = TextEditingController(text: '80');
  final _localPort = TextEditingController(text: '8080');
  String _kind = 'local';
  bool _submitted = false;
  bool _busy = false;

  @override
  void dispose() {
    _host.dispose();
    _remoteHost.dispose();
    _remotePort.dispose();
    _localPort.dispose();
    super.dispose();
  }

  bool get _dynamic => _kind == 'dynamic';

  String? _hostErr() => _submitted ? NewTunnelValidators.target(_host.text) : null;
  String? _remoteHostErr() =>
      _submitted && !_dynamic ? NewTunnelValidators.remoteHost(_remoteHost.text) : null;
  String? _remotePortErr() => _submitted && !_dynamic
      ? NewTunnelValidators.port(_remotePort.text, required: true)
      : null;
  String? _localPortErr() =>
      _submitted ? NewTunnelValidators.port(_localPort.text, required: _dynamic) : null;

  Future<void> _submit() async {
    setState(() => _submitted = true);
    if (NewTunnelValidators.target(_host.text) != null ||
        (!_dynamic &&
            (NewTunnelValidators.remoteHost(_remoteHost.text) != null ||
                NewTunnelValidators.port(_remotePort.text, required: true) != null)) ||
        NewTunnelValidators.port(_localPort.text, required: _dynamic) != null) {
      return;
    }
    final values = NewTunnelValues(
      host: _host.text.trim(),
      kind: _kind,
      remoteHost: _dynamic || _remoteHost.text.trim().isEmpty
          ? 'localhost'
          : _remoteHost.text.trim(),
      remotePort: _dynamic ? 0 : int.parse(_remotePort.text.trim()),
      localPort: int.tryParse(_localPort.text.trim()),
    );
    setState(() => _busy = true);
    final nav = Navigator.of(context);
    try {
      await widget.run(values);
      if (mounted) nav.pop();
    } catch (e, st) {
      if (mounted) nav.pop();
      widget.onError(e, st, values);
    }
  }

  @override
  Widget build(BuildContext context) {
    void changed() => setState(() {});
    return AlertDialog(
      backgroundColor: const Color(0xFF1E2430),
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: _kind,
                decoration: const InputDecoration(labelText: 'Forward Type'),
                dropdownColor: const Color(0xFF1E2430),
                items: const [
                  DropdownMenuItem(value: 'local', child: Text('Local Forward (-L)')),
                  DropdownMenuItem(value: 'dynamic', child: Text('SOCKS5 Proxy (-D)')),
                  DropdownMenuItem(value: 'remote', child: Text('Remote Forward (-R)')),
                ],
                onChanged: _busy
                    ? null
                    : (v) {
                        if (v != null) setState(() => _kind = v);
                      },
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('tunnel_target'),
                controller: _host,
                enabled: !_busy,
                onChanged: (_) => changed(),
                decoration: InputDecoration(
                  labelText: 'SSH Target',
                  hintText: 'e.g. user@server.com or ssh_config alias',
                  errorText: _hostErr(),
                ),
              ),
              const SizedBox(height: 12),
              if (!_dynamic) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 2,
                      child: TextField(
                        key: const Key('tunnel_remote_host'),
                        controller: _remoteHost,
                        enabled: !_busy,
                        onChanged: (_) => changed(),
                        decoration: InputDecoration(
                          labelText: 'Remote Host',
                          hintText: 'localhost',
                          errorText: _remoteHostErr(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const Key('tunnel_remote_port'),
                        controller: _remotePort,
                        enabled: !_busy,
                        onChanged: (_) => changed(),
                        decoration: InputDecoration(
                          labelText: 'Remote Port',
                          errorText: _remotePortErr(),
                        ),
                        keyboardType: TextInputType.number,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                key: const Key('tunnel_local_port'),
                controller: _localPort,
                enabled: !_busy,
                onChanged: (_) => changed(),
                decoration: InputDecoration(
                  labelText: _dynamic ? 'Local SOCKS5 Port' : 'Local Port',
                  hintText: _dynamic ? '1080' : 'e.g. 8080 (optional)',
                  errorText: _localPortErr(),
                ),
                keyboardType: TextInputType.number,
              ),
              if (_busy) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(key: Key('tunnel_progress')),
                const SizedBox(height: 6),
                const Text('Creating tunnel…', style: TextStyle(fontSize: 12)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('tunnel_submit'),
          style: widget.submitColor == null
              ? null
              : FilledButton.styleFrom(
                  backgroundColor: widget.submitColor,
                  foregroundColor: widget.submitForeground,
                ),
          onPressed: _busy ? null : _submit,
          child: const Text('Start Tunnel'),
        ),
      ],
    );
  }
}
