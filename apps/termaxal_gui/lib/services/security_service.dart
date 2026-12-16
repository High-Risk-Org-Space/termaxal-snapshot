// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

/// Snapshot of device-level security posture checks (Android-focused; safe
/// defaults on desktop).
class DeviceSecurityPosture {
  final bool screenSecure;
  final bool hideOverlaysSupported;
  final String? thirdPartyIme;
  final List<String> accessibilityServices;
  final bool adbEnabled;

  const DeviceSecurityPosture({
    this.screenSecure = false,
    this.hideOverlaysSupported = false,
    this.thirdPartyIme,
    this.accessibilityServices = const [],
    this.adbEnabled = false,
  });

  bool get hasWarnings =>
      thirdPartyIme != null || accessibilityServices.isNotEmpty || adbEnabled;
}

/// Device-level security helpers:
/// - `FLAG_SECURE` + `HIDE_NON_SYSTEM_OVERLAY_WINDOWS` (Android)
/// - Sensitive clipboard copy (`EXTRA_IS_SENSITIVE` on Android 13+) + auto-clear
/// - Non-system IME / Accessibility Service / ADB posture detection
class SecurityService {
  static const MethodChannel _channel = MethodChannel('termaxal/security');
  static Timer? _desktopClearTimer;

  static Future<DeviceSecurityPosture> getPosture() async {
    if (kIsWeb || !Platform.isAndroid) {
      return const DeviceSecurityPosture();
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getDeviceSecurityPosture');
      if (raw == null) return const DeviceSecurityPosture();
      final a11y = (raw['accessibilityServices'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      return DeviceSecurityPosture(
        screenSecure: raw['screenSecure'] == true,
        hideOverlaysSupported: raw['hideOverlaysSupported'] == true,
        thirdPartyIme: raw['thirdPartyIme'] as String?,
        accessibilityServices: a11y,
        adbEnabled: raw['adbEnabled'] == true,
      );
    } on MissingPluginException {
      return const DeviceSecurityPosture();
    } catch (_) {
      return const DeviceSecurityPosture();
    }
  }

  static Future<bool> setScreenSecure(bool enabled) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setScreenSecure',
            {'enabled': enabled},
          ) ??
          enabled;
    } catch (_) {
      return false;
    }
  }

  /// Copies [text] to the clipboard as a sensitive secret (masked in Android 13+
  /// clipboard previews) and clears it automatically after [clearAfter].
  static Future<void> copySensitive(
    String text, {
    Duration clearAfter = const Duration(seconds: 20),
  }) async {
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>('copySensitive', {
          'text': text,
          'clearAfterSeconds': clearAfter.inSeconds,
        });
        return;
      } catch (_) {}
    }
    await Clipboard.setData(ClipboardData(text: text));
    _desktopClearTimer?.cancel();
    if (clearAfter > Duration.zero) {
      _desktopClearTimer = Timer(clearAfter, () async {
        try {
          final current = await Clipboard.getData(Clipboard.kTextPlain);
          if (current?.text == text) {
            await Clipboard.setData(const ClipboardData(text: ''));
          }
        } catch (_) {}
      });
    }
  }
}
