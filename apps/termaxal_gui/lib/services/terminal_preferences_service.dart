// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:convert';
import 'dart:io';

enum VirtualKeyboardMode {
  autoDetect,
  alwaysShow,
  alwaysHide,
}

enum TabCloseAction {
  ask,
  disconnect,
}

enum PredictiveEchoMode {
  auto,      // Automatically engage when latency >= 70ms
  alwaysOn,  // Always simulate local printable input immediately
  disabled,  // Disabled
}

/// Manages persistent terminal workstation preferences, including:
/// - Virtual on-screen modifier bar (Ctrl/Alt/Esc/Arrows) visibility & auto-detection.
/// - Tab closing behavior (Disconnect vs Terminate).
/// - Predictive speculative text input simulation for high latency connections.
/// - Shared tmux sessions: follow the other terminal's size, or take over with this window's.
/// Programs asking to read the clipboard (OSC 52): ask each time, always allow,
/// or never allow.
enum ClipboardReadPolicy { ask, allow, deny }

class TerminalPreferencesService {
  static VirtualKeyboardMode _keyboardMode = VirtualKeyboardMode.autoDetect;
  static TabCloseAction _tabCloseAction = TabCloseAction.ask;
  static PredictiveEchoMode _predictiveEchoMode = PredictiveEchoMode.auto;
  static bool _tmuxTakeOver = false;
  static bool _copyOnSelect = false;
  static bool _confirmMultilinePaste = true;
  static ClipboardReadPolicy _clipboardRead = ClipboardReadPolicy.ask;
  static bool _loaded = false;

  static File _getConfigFile() {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    return File('$home/.config/termaxal/terminal_prefs.json');
  }

  static void loadSync() {
    _loaded = true;
    try {
      final f = _getConfigFile();
      if (f.existsSync()) {
        final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final modeStr = data['virtual_keyboard_mode'] as String?;
        if (modeStr == 'alwaysShow') {
          _keyboardMode = VirtualKeyboardMode.alwaysShow;
        } else if (modeStr == 'alwaysHide') {
          _keyboardMode = VirtualKeyboardMode.alwaysHide;
        } else {
          _keyboardMode = VirtualKeyboardMode.autoDetect;
        }

        final closeStr = data['tab_close_action'] as String?;
        if (closeStr == 'disconnect') {
          _tabCloseAction = TabCloseAction.disconnect;
        } else {
          _tabCloseAction = TabCloseAction.ask;
        }

        final echoStr = data['predictive_echo_mode'] as String?;
        if (echoStr == 'alwaysOn') {
          _predictiveEchoMode = PredictiveEchoMode.alwaysOn;
        } else if (echoStr == 'disabled') {
          _predictiveEchoMode = PredictiveEchoMode.disabled;
        } else {
          _predictiveEchoMode = PredictiveEchoMode.auto;
        }

        _tmuxTakeOver = data['tmux_take_over'] as bool? ?? false;
        _copyOnSelect = data['copy_on_select'] as bool? ?? false;
        _confirmMultilinePaste = data['confirm_multiline_paste'] as bool? ?? true;
        _clipboardRead = ClipboardReadPolicy.values.asNameMap()[data['clipboard_read'] as String? ?? ''] ??
            ClipboardReadPolicy.ask;
      }
    } catch (_) {}
  }

  static Future<void> load() async {
    loadSync();
  }

  static VirtualKeyboardMode get keyboardMode {
    if (!_loaded) loadSync();
    return _keyboardMode;
  }

  static TabCloseAction get tabCloseAction {
    if (!_loaded) loadSync();
    return _tabCloseAction;
  }

  static PredictiveEchoMode get predictiveEchoMode {
    if (!_loaded) loadSync();
    return _predictiveEchoMode;
  }

  /// When a shell's tmux session is also attached from a terminal outside Termaxal:
  /// false keeps that terminal's size (it isn't disturbed), true makes this view act
  /// as its own tmux client with the window's size (tmux then follows whichever
  /// client was resized or used last). Default for new tabs; each tab can switch.
  static bool get tmuxTakeOver {
    if (!_loaded) loadSync();
    return _tmuxTakeOver;
  }

  static Future<void> setTmuxTakeOver(bool value) async {
    _tmuxTakeOver = value;
    await _save();
  }

  /// Copy text to the clipboard as soon as it is selected.
  static bool get copyOnSelect {
    if (!_loaded) loadSync();
    return _copyOnSelect;
  }

  static Future<void> setCopyOnSelect(bool value) async {
    _copyOnSelect = value;
    await _save();
  }

  /// Ask before pasting several lines into an app that doesn't take bracketed
  /// paste (each line break would run a command).
  static bool get confirmMultilinePaste {
    if (!_loaded) loadSync();
    return _confirmMultilinePaste;
  }

  static Future<void> setConfirmMultilinePaste(bool value) async {
    _confirmMultilinePaste = value;
    await _save();
  }

  /// Whether programs in the terminal may read the clipboard (OSC 52 query).
  static ClipboardReadPolicy get clipboardRead {
    if (!_loaded) loadSync();
    return _clipboardRead;
  }

  static Future<void> setClipboardRead(ClipboardReadPolicy value) async {
    _clipboardRead = value;
    await _save();
  }

  static Future<void> setPredictiveEchoMode(PredictiveEchoMode mode) async {
    _predictiveEchoMode = mode;
    await _save();
  }

  /// Determines whether the on-screen virtual modifier bar should be displayed.
  /// In auto-detect mode:
  /// - Desktop OS (Linux, macOS, Windows): Hidden (physical keyboard is present).
  /// - Mobile OS (Android, iOS): Visible (touch screen with soft keyboard).
  static bool isVirtualBarVisible() {
    if (!_loaded) loadSync();
    switch (_keyboardMode) {
      case VirtualKeyboardMode.alwaysShow:
        return true;
      case VirtualKeyboardMode.alwaysHide:
        return false;
      case VirtualKeyboardMode.autoDetect:
        if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
          return false;
        }
        return true;
    }
  }

  static Future<void> setKeyboardMode(VirtualKeyboardMode mode) async {
    _keyboardMode = mode;
    await _save();
  }

  static Future<void> setTabCloseAction(TabCloseAction action) async {
    _tabCloseAction = action;
    await _save();
  }

  /// Toggles between visible and hidden, setting an explicit preference.
  static Future<bool> toggleVirtualBar() async {
    final currentlyVisible = isVirtualBarVisible();
    final newMode = currentlyVisible ? VirtualKeyboardMode.alwaysHide : VirtualKeyboardMode.alwaysShow;
    await setKeyboardMode(newMode);
    return isVirtualBarVisible();
  }

  static Future<void> _save() async {
    try {
      final f = _getConfigFile();
      f.parent.createSync(recursive: true);
      await f.writeAsString(jsonEncode({
        'virtual_keyboard_mode': _keyboardMode.name,
        'tab_close_action': _tabCloseAction.name,
        'predictive_echo_mode': _predictiveEchoMode.name,
        'tmux_take_over': _tmuxTakeOver,
        'copy_on_select': _copyOnSelect,
        'confirm_multiline_paste': _confirmMultilinePaste,
        'clipboard_read': _clipboardRead.name,
      }));
    } catch (_) {}
  }
}
