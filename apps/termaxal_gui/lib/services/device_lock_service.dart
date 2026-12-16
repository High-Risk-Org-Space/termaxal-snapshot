// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

/// Platform bridge for unlocking the E2EE Vault with the OS device lock
/// (biometrics, PIN, pattern, or device password) while keeping the master
/// passphrase as a full cryptographic backup.
class DeviceLockService {
  static const MethodChannel _channel = MethodChannel('termaxal/vault_auth');

  /// Returns true when the current device has a secure lock screen configured
  /// and supports wrapping the vault backup passphrase in hardware-backed
  /// keystore storage.
  static Future<bool> isDeviceLockAvailable() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isDeviceLockAvailable') ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Returns true if a device-lock-wrapped backup passphrase is stored locally.
  static Future<bool> hasEnrolledPassphrase() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('hasEnrolledPassphrase') ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Prompts the user to verify their device lock and, on success, wraps
  /// [passphrase] in AndroidKeyStore (AES-256-GCM). Returns false if cancelled.
  static Future<bool> enrollWithDeviceLock(String passphrase) async {
    if (!Platform.isAndroid) return false;
    return await _channel.invokeMethod<bool>(
          'enrollWithDeviceLock',
          {'passphrase': passphrase},
        ) ??
        false;
  }

  /// Prompts the user to verify their device lock and returns the unwrapped
  /// vault passphrase, or null if the user cancelled.
  static Future<String?> unlockWithDeviceLock() async {
    if (!Platform.isAndroid) return null;
    return await _channel.invokeMethod<String>('unlockWithDeviceLock');
  }

  /// Removes any locally wrapped passphrase.
  static Future<void> clearDeviceLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('clearDeviceLock');
    } catch (_) {}
  }

  /// Generates a strong, readable backup passphrase (4 groups of 5 characters)
  /// using [Random.secure] for users initializing with Device Lock.
  static String generateBackupPassphrase() {
    const alphabet = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789';
    final rng = Random.secure();
    final groups = List.generate(4, (_) {
      return List.generate(5, (_) => alphabet[rng.nextInt(alphabet.length)]).join();
    });
    return groups.join('-');
  }
}
