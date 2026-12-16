// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:convert';
import 'dart:io';

/// Manages persistent security standards alert settings and item-level dismissals.
/// Allows users to permanently toggle off security alert icons globally,
/// or permanently mute alerts for specific keys/hosts.
class SecurityAlertsService {
  static bool _enabled = true;
  static final Set<String> _dismissedItems = {};
  static bool _loaded = false;

  static bool get isEnabled {
    if (!_loaded) {
      loadSync();
    }
    return _enabled;
  }

  static Set<String> get dismissedItems {
    if (!_loaded) {
      loadSync();
    }
    return Set.unmodifiable(_dismissedItems);
  }

  static File _getConfigFile() {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    return File('$home/.config/termaxal/security_alerts_config.json');
  }

  static void loadSync() {
    _loaded = true;
    try {
      final f = _getConfigFile();
      if (f.existsSync()) {
        final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        _enabled = data['show_alerts'] as bool? ?? true;
        final list = (data['dismissed_items'] as List<dynamic>?) ?? [];
        _dismissedItems.clear();
        for (final item in list) {
          _dismissedItems.add(item.toString());
        }
      }
    } catch (_) {}
  }

  static Future<void> load() async {
    loadSync();
  }

  static Future<void> _save() async {
    try {
      final f = _getConfigFile();
      f.parent.createSync(recursive: true);
      await f.writeAsString(jsonEncode({
        'show_alerts': _enabled,
        'dismissed_items': _dismissedItems.toList(),
      }));
    } catch (_) {}
  }

  /// Check whether an alert icon should be shown for a given item ID (e.g. 'key:id_rsa')
  static bool isAlertActive(String itemId, bool hasIssue) {
    if (!hasIssue) return false;
    if (!isEnabled) return false;
    return !_dismissedItems.contains(itemId);
  }

  /// Permanently toggle all security alert icons ON or OFF
  static Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    await _save();
  }

  /// Permanently mute the alert for a specific item (e.g. 'key:id_rsa')
  static Future<void> dismiss(String itemId) async {
    _dismissedItems.add(itemId);
    await _save();
  }

  /// Unmute an item
  static Future<void> unmute(String itemId) async {
    _dismissedItems.remove(itemId);
    await _save();
  }

  /// Reset all dismissed items
  static Future<void> resetAll() async {
    _dismissedItems.clear();
    _enabled = true;
    await _save();
  }
}
