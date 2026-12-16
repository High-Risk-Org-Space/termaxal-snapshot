// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'package:flutter/material.dart';

import '../services/ipc_client.dart';

/// Prompts the user for the passphrase of an encrypted SSH private key.
///
/// The passphrase is never persisted or logged; it is returned once for the
/// active connection attempt and the input controller is cleared on dispose.
Future<String?> promptKeyPassphrase(
  BuildContext context, {
  required String keyPath,
  required String host,
  bool wrongPassphrase = false,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _KeyPassphraseDialog(
      keyPath: keyPath,
      host: host,
      wrongPassphrase: wrongPassphrase,
    ),
  );
}

/// Runs [action] and, if the daemon responds with `PASSPHRASE_REQUIRED` (-32020),
/// prompts the user for the key passphrase and retries in memory without storing
/// the passphrase anywhere. Returns `null` if the user cancels the prompt.
Future<T?> runWithPassphrasePrompt<T>(
  BuildContext context,
  Future<T> Function(String? keyPassphrase) action,
) async {
  String? passphrase;
  while (true) {
    try {
      return await action(passphrase);
    } on RpcException catch (e) {
      if (!e.isPassphraseRequired) rethrow;
      if (!context.mounted) return null;
      final data = e.data is Map ? Map<String, dynamic>.from(e.data as Map) : const <String, dynamic>{};
      final keyPath = (data['key_path'] as String?) ?? 'SSH key';
      final host = (data['host'] as String?) ?? '';
      final wrong = data['wrong_passphrase'] == true;
      passphrase = await promptKeyPassphrase(
        context,
        keyPath: keyPath,
        host: host,
        wrongPassphrase: wrong,
      );
      if (passphrase == null) {
        return null;
      }
    }
  }
}

class _KeyPassphraseDialog extends StatefulWidget {
  final String keyPath;
  final String host;
  final bool wrongPassphrase;

  const _KeyPassphraseDialog({
    required this.keyPath,
    required this.host,
    required this.wrongPassphrase,
  });

  @override
  State<_KeyPassphraseDialog> createState() => _KeyPassphraseDialogState();
}

class _KeyPassphraseDialogState extends State<_KeyPassphraseDialog> {
  static const Color _signature = Color(0xFF99AEBB);
  final TextEditingController _controller = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _controller.clear();
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text;
    if (value.isEmpty) return;
    Navigator.of(context).pop(value);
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
          const Icon(Icons.key_outlined, color: _signature, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'SSH Key Passphrase',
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
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.host.isNotEmpty
                  ? '${widget.keyPath}  •  ${widget.host}'
                  : widget.keyPath,
              style: TextStyle(
                color: _signature,
                fontFamily: 'monospace',
                fontSize: bodySize,
              ),
              overflow: TextOverflow.ellipsis,
            ),
            if (widget.wrongPassphrase) ...[
              const SizedBox(height: 8),
              Text(
                'Incorrect passphrase. Try again.',
                style: TextStyle(color: const Color(0xFFFF8B8B), fontSize: bodySize),
              ),
            ],
            const SizedBox(height: 14),
            TextField(
              controller: _controller,
              autofocus: true,
              obscureText: _obscure,
              enableSuggestions: false,
              autocorrect: false,
              style: TextStyle(color: Colors.white, fontSize: bodySize),
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: 'Passphrase',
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
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                    color: Colors.white60,
                    size: 18,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text('Cancel', style: TextStyle(color: Colors.white70, fontSize: bodySize)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _signature),
          onPressed: _submit,
          child: Text(
            'Unlock',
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
