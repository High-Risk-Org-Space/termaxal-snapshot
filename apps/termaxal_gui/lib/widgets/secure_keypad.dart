// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:math';

import 'package:flutter/material.dart';

/// Shows an in-app software keypad that bypasses the OS keyboard (IME) and
/// autofill entirely, protecting passphrases/passwords from untrusted IMEs.
Future<String?> showSecureKeypadDialog(
  BuildContext context, {
  String title = 'Secure In-App Keypad',
  String initialValue = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => _SecureKeypadDialog(
      title: title,
      initialValue: initialValue,
    ),
  );
}

class _SecureKeypadDialog extends StatefulWidget {
  final String title;
  final String initialValue;

  const _SecureKeypadDialog({
    required this.title,
    required this.initialValue,
  });

  @override
  State<_SecureKeypadDialog> createState() => _SecureKeypadDialogState();
}

class _SecureKeypadDialogState extends State<_SecureKeypadDialog> {
  static const _digitsBase = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0'];
  static const _row1Lower = ['q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p'];
  static const _row2Lower = ['a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l'];
  static const _row3Lower = ['z', 'x', 'c', 'v', 'b', 'n', 'm'];
  static const _symbols1 = ['!', '@', '#', r'$', '%', '^', '&', '*', '(', ')'];
  static const _symbols2 = ['-', '_', '=', '+', '[', ']', '{', '}', '|'];
  static const _symbols3 = [';', ':', "'", '"', ',', '.', '/', '?', '~'];

  late String _value;
  bool _obscure = true;
  bool _shift = false;
  bool _symbols = false;
  bool _shuffled = false;
  List<String> _digits = List.of(_digitsBase);

  @override
  void initState() {
    super.initState();
    _value = widget.initialValue;
  }

  void _toggleShuffle() {
    setState(() {
      _shuffled = !_shuffled;
      _digits = List.of(_digitsBase);
      if (_shuffled) {
        _digits.shuffle(Random.secure());
      }
    });
  }

  void _append(String ch) {
    setState(() {
      _value += ch;
      if (_shift) _shift = false;
    });
  }

  void _backspace() {
    if (_value.isEmpty) return;
    setState(() {
      _value = _value.substring(0, _value.length - 1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final row1 = _symbols
        ? _symbols1
        : (_shift ? _row1Lower.map((c) => c.toUpperCase()).toList() : _row1Lower);
    final row2 = _symbols
        ? _symbols2
        : (_shift ? _row2Lower.map((c) => c.toUpperCase()).toList() : _row2Lower);
    final row3 = _symbols
        ? _symbols3
        : (_shift ? _row3Lower.map((c) => c.toUpperCase()).toList() : _row3Lower);

    return AlertDialog(
      backgroundColor: const Color(0xFF1E2430),
      title: Row(
        children: [
          const Icon(Icons.security, size: 18, color: Color(0xFF99AEBB)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.title,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: _shuffled ? 'Reset digit order' : 'Shuffle digits',
            icon: Icon(
              Icons.shuffle,
              size: 18,
              color: _shuffled ? const Color(0xFF99AEBB) : Colors.white54,
            ),
            onPressed: _toggleShuffle,
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF141821),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF99AEBB).withValues(alpha: 0.35)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _value.isEmpty
                          ? ' '
                          : (_obscure ? '•' * _value.length : _value),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 15,
                        color: Colors.white,
                        letterSpacing: 1.2,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                      size: 18,
                      color: Colors.white70,
                    ),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                  if (_value.isNotEmpty)
                    IconButton(
                      tooltip: 'Clear',
                      icon: const Icon(Icons.clear, size: 18, color: Colors.white54),
                      onPressed: () => setState(() => _value = ''),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            _buildRow(_digits),
            const SizedBox(height: 6),
            _buildRow(row1),
            const SizedBox(height: 6),
            _buildRow(row2),
            const SizedBox(height: 6),
            Row(
              children: [
                _actionKey(
                  label: _symbols ? 'ABC' : '#+=',
                  active: _symbols,
                  onTap: () => setState(() => _symbols = !_symbols),
                ),
                if (!_symbols)
                  _actionKey(
                    icon: Icons.arrow_upward,
                    active: _shift,
                    onTap: () => setState(() => _shift = !_shift),
                  ),
                ...row3.map(_charKey),
                _actionKey(
                  icon: Icons.backspace_outlined,
                  onTap: _backspace,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _actionKey(
                    label: 'Space',
                    onTap: () => _append(' '),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF99AEBB),
            foregroundColor: const Color(0xFF141821),
          ),
          onPressed: () => Navigator.pop(context, _value),
          child: const Text('Apply'),
        ),
      ],
    );
  }

  Widget _buildRow(List<String> keys) {
    return Row(
      children: keys.map(_charKey).toList(),
    );
  }

  Widget _charKey(String ch) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => _append(ch),
          child: Container(
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xFF283040),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: Colors.white12),
            ),
            child: Text(
              ch,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionKey({
    String? label,
    IconData? icon,
    bool active = false,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFF99AEBB) : const Color(0xFF232A38),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: Colors.white12),
          ),
          child: icon != null
              ? Icon(
                  icon,
                  size: 16,
                  color: active ? const Color(0xFF141821) : Colors.white70,
                )
              : Text(
                  label ?? '',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: active ? const Color(0xFF141821) : Colors.white70,
                  ),
                ),
        ),
      ),
    );
  }
}
