// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/ipc_client.dart';
import '../widgets/secure_keypad.dart';
import 'passphrase_dialog.dart';

/// Prompts the user to verify and trust an unknown SSH host key (TOFU).
/// Returns the approved fingerprint, or `null` if the user rejects the key.
/// Nothing is saved to known_hosts unless the user accepts.
Future<String?> promptTrustHostKey(
  BuildContext context, {
  required String host,
  required int port,
  required String algorithm,
  required String fingerprint,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _TrustHostKeyDialog(
      host: host,
      port: port,
      algorithm: algorithm,
      fingerprint: fingerprint,
    ),
  );
}

/// Shows the "Set Up Your SSH Key" dialog, which installs a local public key
/// onto [initialHost] via an ephemeral one-time password check (`ssh-copy-id`).
///
/// The password is never persisted or logged and is cleared on dispose.
Future<KeyInstallResult?> showSetupKeyDialog(
  BuildContext context, {
  required TermaxalClient client,
  String? initialHost,
  String? initialKeyNameOrPath,
  bool lockHost = false,
}) {
  return showDialog<KeyInstallResult>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _SetupKeyDialog(
      client: client,
      initialHost: initialHost ?? '',
      initialKeyNameOrPath: initialKeyNameOrPath,
      lockHost: lockHost,
    ),
  );
}

/// Connection parameters updated interactively by [runWithAuthPrompts].
class AuthPromptOptions {
  final String? identity;
  final String? trustHostKey;
  final String? keyPassphrase;

  const AuthPromptOptions({
    this.identity,
    this.trustHostKey,
    this.keyPassphrase,
  });
}

/// Runs [action] and transparently handles interactive SSH prompts:
/// - `HOST_KEY_UNKNOWN` (-32010): prompts TOFU fingerprint approval and retries.
/// - `PASSPHRASE_REQUIRED` (-32020): prompts ephemeral key passphrase and retries.
/// - `AUTH_FAILED` (-32012) when server accepts password auth: opens "Set Up Your Key"
///   (one-time password -> install public key) and retries with the installed key.
///
/// Returns `null` if the user cancels a prompt.
Future<T?> runWithAuthPrompts<T>(
  BuildContext context, {
  required TermaxalClient client,
  required String host,
  required Future<T> Function(AuthPromptOptions opts) action,
}) async {
  String? identity;
  String? trustHostKey;
  String? keyPassphrase;
  bool offeredKeySetup = false;

  while (true) {
    try {
      return await action(
        AuthPromptOptions(
          identity: identity,
          trustHostKey: trustHostKey,
          keyPassphrase: keyPassphrase,
        ),
      );
    } on RpcException catch (e) {
      if (!context.mounted) return null;

      if (e.isVpnDisconnected) {
        final data = e.data is Map
            ? Map<String, dynamic>.from(e.data as Map)
            : const <String, dynamic>{};
        final retry = await promptVpnDisconnected(
          context,
          vpnName: (data['vpn_name'] as String?) ?? 'VPN',
          target: (data['target'] as String?) ?? host,
          reason: (data['reason'] as String?) ?? e.message,
          hint: (data['hint'] as String?) ?? 'Connect your VPN and retry.',
        );
        if (retry != true) return null;
        continue;
      }

      if (e.isHostKeyUnknown) {
        final data = e.data is Map
            ? Map<String, dynamic>.from(e.data as Map)
            : const <String, dynamic>{};
        final fp = (data['fingerprint'] as String?) ?? '';
        if (fp.isEmpty || trustHostKey == fp) rethrow;
        final approved = await promptTrustHostKey(
          context,
          host: (data['host'] as String?) ?? host,
          port: (data['port'] as int?) ?? 22,
          algorithm: (data['algorithm'] as String?) ?? 'SSH',
          fingerprint: fp,
        );
        if (approved == null) {
          if (context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
              content: Text(
                  'Host key for ${(data['host'] as String?) ?? host} rejected. Connection aborted; nothing was saved.'),
            ));
          }
          return null;
        }
        trustHostKey = approved;
        continue;
      }

      if (e.isPassphraseRequired) {
        final data = e.data is Map
            ? Map<String, dynamic>.from(e.data as Map)
            : const <String, dynamic>{};
        final keyPath = (data['key_path'] as String?) ?? 'SSH key';
        final errHost = (data['host'] as String?) ?? host;
        final wrong = data['wrong_passphrase'] == true;
        final entered = await promptKeyPassphrase(
          context,
          keyPath: keyPath,
          host: errHost,
          wrongPassphrase: wrong,
        );
        if (entered == null) return null;
        keyPassphrase = entered;
        continue;
      }

      if (e.isAuthFailed && e.serverAcceptsPassword && !offeredKeySetup) {
        offeredKeySetup = true;
        final installed = await showSetupKeyDialog(
          context,
          client: client,
          initialHost: host,
          lockHost: true,
        );
        if (installed == null) return null;
        identity = installed.keyPath;
        continue;
      }

      rethrow;
    }
  }
}

/// Prompts the user when the target IP/hostname belongs to a VPN overlay
/// that is not currently connected. Returns `true` to retry or `false`/`null` to cancel.
Future<bool?> promptVpnDisconnected(
  BuildContext context, {
  required String vpnName,
  required String target,
  required String reason,
  required String hint,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => _VpnDisconnectedDialog(
      vpnName: vpnName,
      target: target,
      reason: reason,
      hint: hint,
    ),
  );
}

class _VpnDisconnectedDialog extends StatelessWidget {
  final String vpnName;
  final String target;
  final String reason;
  final String hint;

  static const Color _signature = Color(0xFF99AEBB);

  const _VpnDisconnectedDialog({
    required this.vpnName,
    required this.target,
    required this.reason,
    required this.hint,
  });

  @override
  Widget build(BuildContext context) {
    final isDesktop = MediaQuery.of(context).size.width >= 1024;
    final bodySize = isDesktop ? 14.0 : 12.0;

    return AlertDialog(
      backgroundColor: const Color(0xFF161B22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: _signature.withValues(alpha: 0.45)),
      ),
      title: Row(
        children: [
          const Icon(Icons.vpn_lock_outlined, color: Color(0xFFF0B429), size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '$vpnName Not Connected',
              style: TextStyle(
                color: Colors.white,
                fontSize: isDesktop ? 16 : 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              target,
              style: TextStyle(
                color: _signature,
                fontFamily: 'monospace',
                fontSize: bodySize,
                fontWeight: FontWeight.w600,
              ),
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 10),
            Text(
              reason,
              style: TextStyle(color: Colors.white, fontSize: bodySize),
            ),
            const SizedBox(height: 8),
            Text(
              hint,
              style: TextStyle(color: Colors.white70, fontSize: bodySize),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text('Cancel', style: TextStyle(color: Colors.white70, fontSize: bodySize)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _signature),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(
            'Retry',
            style: TextStyle(
              color: Colors.black87,
              fontWeight: FontWeight.w600,
              fontSize: bodySize,
            ),
          ),
        ),
      ],
    );
  }
}

class _TrustHostKeyDialog extends StatelessWidget {
  final String host;
  final int port;
  final String algorithm;
  final String fingerprint;

  static const Color _signature = Color(0xFF99AEBB);

  const _TrustHostKeyDialog({
    required this.host,
    required this.port,
    required this.algorithm,
    required this.fingerprint,
  });

  @override
  Widget build(BuildContext context) {
    final isDesktop = MediaQuery.of(context).size.width >= 1024;
    final bodySize = isDesktop ? 14.0 : 12.0;

    return AlertDialog(
      backgroundColor: const Color(0xFF161B22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: _signature.withValues(alpha: 0.45)),
      ),
      title: Row(
        children: [
          const Icon(Icons.verified_user_outlined, color: _signature, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Verify Host Key',
              style: TextStyle(
                color: Colors.white,
                fontSize: isDesktop ? 16 : 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$host:$port',
              style: TextStyle(
                color: _signature,
                fontFamily: 'monospace',
                fontSize: bodySize,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              "The authenticity of this host can't be established. "
              'Only trust it if the fingerprint matches what you expect.',
              style: TextStyle(color: Colors.white70, fontSize: bodySize),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF0D1117),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0xFF30363D)),
              ),
              child: SelectableText(
                '$algorithm\n$fingerprint',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: 'monospace',
                  fontSize: bodySize,
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text('Reject', style: TextStyle(color: Colors.white70, fontSize: bodySize)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _signature),
          onPressed: () => Navigator.of(context).pop(fingerprint),
          child: Text(
            'Trust & Continue',
            style: TextStyle(
              color: Colors.black87,
              fontWeight: FontWeight.w600,
              fontSize: bodySize,
            ),
          ),
        ),
      ],
    );
  }
}

class _SetupKeyDialog extends StatefulWidget {
  final TermaxalClient client;
  final String initialHost;
  final String? initialKeyNameOrPath;
  final bool lockHost;

  const _SetupKeyDialog({
    required this.client,
    required this.initialHost,
    this.initialKeyNameOrPath,
    required this.lockHost,
  });

  @override
  State<_SetupKeyDialog> createState() => _SetupKeyDialogState();
}

class _SetupKeyDialogState extends State<_SetupKeyDialog> {
  static const Color _signature = Color(0xFF99AEBB);
  static const String _generateNewSentinel = '__generate_new_ed25519__';

  late final TextEditingController _hostCtrl;
  final TextEditingController _passwordCtrl = TextEditingController();

  List<SshKeyInfo> _keys = const [];
  String _selectedKey = _generateNewSentinel;
  bool _loadingKeys = true;
  bool _submitting = false;
  bool _obscure = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _hostCtrl = TextEditingController(text: widget.initialHost);
    _loadKeys();
  }

  @override
  void dispose() {
    _passwordCtrl.clear();
    _passwordCtrl.dispose();
    _hostCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadKeys() async {
    try {
      final loaded = await widget.client.listKeys();
      final usable = loaded.where((k) => k.publicKey.isNotEmpty).toList();
      if (!mounted) return;
      String selected = _generateNewSentinel;
      if (widget.initialKeyNameOrPath != null &&
          usable.any((k) =>
              k.name == widget.initialKeyNameOrPath ||
              k.path == widget.initialKeyNameOrPath)) {
        selected = usable
            .firstWhere((k) =>
                k.name == widget.initialKeyNameOrPath ||
                k.path == widget.initialKeyNameOrPath)
            .path;
      } else if (usable.isNotEmpty) {
        final preferred = usable.where((k) => k.name == 'id_ed25519');
        selected = preferred.isNotEmpty ? preferred.first.path : usable.first.path;
      }
      setState(() {
        _keys = usable;
        _selectedKey = selected;
        _loadingKeys = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _keys = const [];
        _selectedKey = _generateNewSentinel;
        _loadingKeys = false;
      });
    }
  }

  String _normalizeHostInput(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('ssh://')) {
      try {
        final uri = Uri.parse(trimmed);
        if (uri.host.isNotEmpty) {
          final userPrefix = uri.userInfo.isNotEmpty ? '${uri.userInfo}@' : '';
          final portSuffix = uri.hasPort && uri.port != 22 ? ':${uri.port}' : '';
          return '$userPrefix${uri.host}$portSuffix';
        }
      } catch (_) {}
    }
    return trimmed;
  }

  Future<void> _submit() async {
    final host = _normalizeHostInput(_hostCtrl.text);
    final password = _passwordCtrl.text;
    if (host.isEmpty) {
      setState(() => _error = 'Enter a target host (user@host).');
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = 'Enter the one-time password.');
      return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    final forceGenerate = _selectedKey == _generateNewSentinel;
    String? trustHostKey;

    try {
      while (true) {
        try {
          final res = await widget.client.installKey(
            host: host,
            password: password,
            keyNameOrPath: forceGenerate ? null : _selectedKey,
            generateIfMissing: true,
            forceGenerate: forceGenerate,
            trustHostKey: trustHostKey,
          );
          if (!mounted) return;
          Navigator.of(context).pop(res);
          return;
        } on RpcException catch (e) {
          if (!mounted) return;
          if (e.isHostKeyUnknown) {
            final data = e.data is Map
                ? Map<String, dynamic>.from(e.data as Map)
                : const <String, dynamic>{};
            final fp = (data['fingerprint'] as String?) ?? '';
            if (fp.isEmpty || trustHostKey == fp) rethrow;
            final approved = await promptTrustHostKey(
              context,
              host: (data['host'] as String?) ?? host,
              port: (data['port'] as int?) ?? 22,
              algorithm: (data['algorithm'] as String?) ?? 'SSH',
              fingerprint: fp,
            );
            if (approved == null) {
              if (!mounted) return;
              setState(() {
                _submitting = false;
                _error = 'Host key rejected. Connection aborted; nothing was saved.';
              });
              return;
            }
            trustHostKey = approved;
            continue;
          }
          if (e.isVpnDisconnected) {
            final data = e.data is Map
                ? Map<String, dynamic>.from(e.data as Map)
                : const <String, dynamic>{};
            final reason = (data['reason'] as String?) ?? e.message;
            final hint = (data['hint'] as String?) ?? '';
            setState(() {
              _submitting = false;
              _error = hint.isNotEmpty ? '$reason $hint' : reason;
            });
            return;
          }
          if (e.isAuthFailed) {
            setState(() {
              _submitting = false;
              _error = 'Authentication failed. Check username and password.';
            });
            return;
          }
          setState(() {
            _submitting = false;
            _error = e.message;
          });
          return;
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = MediaQuery.of(context).size.width >= 1024;
    final bodySize = isDesktop ? 14.0 : 12.0;

    return AlertDialog(
      backgroundColor: const Color(0xFF161B22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: _signature.withValues(alpha: 0.45)),
      ),
      title: Row(
        children: [
          const Icon(Icons.vpn_key_outlined, color: _signature, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Set Up SSH Key',
              style: TextStyle(
                color: Colors.white,
                fontSize: isDesktop ? 16 : 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.lockHost)
              Text(
                _hostCtrl.text,
                style: TextStyle(
                  color: _signature,
                  fontFamily: 'monospace',
                  fontSize: bodySize,
                  fontWeight: FontWeight.w600,
                ),
                overflow: TextOverflow.ellipsis,
              )
            else
              TextField(
                controller: _hostCtrl,
                enabled: !_submitting,
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: 'monospace',
                  fontSize: bodySize,
                ),
                decoration: InputDecoration(
                  labelText: 'Host (user@host)',
                  labelStyle: TextStyle(color: Colors.white70, fontSize: bodySize),
                  filled: true,
                  fillColor: const Color(0xFF0D1117),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: Color(0xFF30363D)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: _signature),
                  ),
                ),
              ),
            const SizedBox(height: 14),
            if (_loadingKeys)
              const LinearProgressIndicator(minHeight: 2)
            else
              DropdownButtonFormField<String>(
                initialValue: _selectedKey,
                isExpanded: true,
                dropdownColor: const Color(0xFF161B22),
                style: TextStyle(color: Colors.white, fontSize: bodySize),
                decoration: InputDecoration(
                  labelText: 'SSH Key',
                  labelStyle: TextStyle(color: Colors.white70, fontSize: bodySize),
                  filled: true,
                  fillColor: const Color(0xFF0D1117),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: Color(0xFF30363D)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: _signature),
                  ),
                ),
                items: [
                  for (final k in _keys)
                    DropdownMenuItem(
                      value: k.path,
                      child: Text(
                        '${k.name} (${k.algorithm})',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: bodySize),
                      ),
                    ),
                  DropdownMenuItem(
                    value: _generateNewSentinel,
                    child: Text(
                      'Generate new Ed25519 key',
                      style: TextStyle(color: _signature, fontSize: bodySize),
                    ),
                  ),
                ],
                onChanged: _submitting
                    ? null
                    : (v) {
                        if (v != null) setState(() => _selectedKey = v);
                      },
              ),
            const SizedBox(height: 14),
            TextField(
              controller: _passwordCtrl,
              autofocus: widget.lockHost || widget.initialHost.trim().isNotEmpty,
              enabled: !_submitting,
              obscureText: _obscure,
              enableIMEPersonalizedLearning: false,
              enableSuggestions: false,
              autocorrect: false,
              autofillHints: const [],
              style: TextStyle(color: Colors.white, fontSize: bodySize),
              onSubmitted: (_) => _submitting ? null : _submit(),
              decoration: InputDecoration(
                labelText: 'One-Time Password',
                labelStyle: TextStyle(color: Colors.white70, fontSize: bodySize),
                filled: true,
                fillColor: const Color(0xFF0D1117),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: const BorderSide(color: Color(0xFF30363D)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: const BorderSide(color: _signature),
                ),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Secure In-App Keypad',
                      icon: const Icon(Icons.dialpad, color: _signature, size: 18),
                      onPressed: _submitting
                          ? null
                          : () async {
                              final entered = await showSecureKeypadDialog(
                                context,
                                title: 'One-Time Password',
                                initialValue: _passwordCtrl.text,
                              );
                              if (entered != null) _passwordCtrl.text = entered;
                            },
                    ),
                    IconButton(
                      icon: Icon(
                        _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        color: Colors.white60,
                        size: 18,
                      ),
                      onPressed: () => setState(() => _obscure = !_obscure),
                    ),
                  ],
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: _error!));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Error message copied to clipboard.'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(color: const Color(0xFFFF8B8B), fontSize: bodySize),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(Icons.copy, size: 14, color: Color(0xFFFF8B8B)),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(null),
          child: Text('Cancel', style: TextStyle(color: Colors.white70, fontSize: bodySize)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _signature),
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87),
                )
              : Text(
                  'Install Key',
                  style: TextStyle(
                    color: Colors.black87,
                    fontWeight: FontWeight.w600,
                    fontSize: bodySize,
                  ),
                ),
        ),
      ],
    );
  }
}
