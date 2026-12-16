// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'models/models.dart';
import 'services/connectivity_service.dart';
import 'services/ipc_client.dart';
import 'services/folder_sync.dart';
import 'services/update_service.dart';
import 'theme/tokens.dart';
import 'views/diagnostic_dialog.dart';
import 'views/new_tunnel_dialog.dart';
import 'views/file_browser.dart';
import 'views/setup_key_dialog.dart';
import 'views/sftp_view.dart';
import 'views/shells_view.dart';
import 'views/switchboard_view.dart';
import 'views/terminal_screen.dart';
import 'views/tools_view.dart';
import 'views/transfer_panel.dart' show minFont;
import 'views/vault_view.dart';
import 'widgets/status_indicator.dart';
import 'widgets/keep_mounted_stack.dart';

/// Registers the bundled third-party notices (Rust crates and Dart packages)
/// with Flutter's licence registry so they are viewable in-app on every
/// platform, including Android where there is no loose text file to open.
/// Flutter/Dart package licences are registered automatically; the Rust
/// inventory in THIRD_PARTY_LICENSES.txt is not, hence this entry.
void registerThirdPartyLicences() {
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
      const ['Termaxal third-party components'],
      await rootBundle.loadString('assets/THIRD_PARTY_LICENSES.txt'),
    );
    yield LicenseEntryWithLineBreaks(
      const ['Termaxal NOTICE'],
      await rootBundle.loadString('assets/NOTICE'),
    );
  });
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  registerThirdPartyLicences();
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: TermaxalColors.canvas,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: TermaxalColors.canvas,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
    );
  }
  runApp(const TermaxalApp());
}

/// Formats the compact daemon badge tunnel/session counts with full labels.
String formatDaemonStatusBadgeSummary(int tunnels, int sessions) {
  if (tunnels <= 0 && sessions <= 0) return '';
  final tunnelLabel = tunnels == 1 ? 'tunnel' : 'tunnels';
  final sessionLabel = sessions == 1 ? 'session' : 'sessions';
  return ' · $tunnels $tunnelLabel · $sessions $sessionLabel';
}

IconData _iconForTabId(String id) {
  switch (id) {
    case 'terminal':
      return Icons.terminal;
    case 'switchboard':
      return Icons.alt_route;
    case 'sessions':
      return Icons.view_timeline_outlined;
    case 'sftp':
      return Icons.folder_shared;
    case 'vault':
      return Icons.security;
    case 'tools':
      return Icons.build_circle_outlined;
    default:
      return Icons.tab;
  }
}

class TermaxalApp extends StatelessWidget {
  const TermaxalApp({super.key});

  static const signatureColor = TermaxalColors.signature;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Termaxal Remote Workstation',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: TermaxalColors.canvas,
        colorScheme: ColorScheme.dark(
          primary: Colors.blueAccent.shade200,
          secondary: signatureColor,
          surface: TermaxalColors.surface,
          secondaryContainer: TermaxalColors.navIndicator,
          onSecondaryContainer: Colors.blueAccent.shade100,
        ),
        navigationRailTheme: const NavigationRailThemeData(
          backgroundColor: TermaxalColors.navBar,
          indicatorColor: TermaxalColors.navIndicator,
          selectedIconTheme: IconThemeData(color: Colors.blueAccent),
          unselectedIconTheme: IconThemeData(color: signatureColor),
          selectedLabelTextStyle: TextStyle(color: Colors.blueAccent, fontWeight: FontWeight.bold, fontSize: 12),
          unselectedLabelTextStyle: TextStyle(color: signatureColor, fontSize: 12),
        ),
        cardColor: TermaxalColors.surface,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF1B2230),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(TermaxalRadius.md),
            borderSide: BorderSide(color: Colors.blueGrey.shade800),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(TermaxalRadius.md),
            borderSide: BorderSide(color: Colors.blueGrey.shade800),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(TermaxalRadius.md),
            borderSide: const BorderSide(color: Colors.blueAccent),
          ),
        ),
      ),
      home: const MainScreen(),
    );
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  final TermaxalClient _client = TermaxalClient();
  DaemonStatus? _daemonStatus;
  Timer? _poller;
  bool _connecting = false;
  String? _connectError;
  bool _isManualRefreshing = false;

  // View Tabs configuration: default landing is Vault (Hosts)
  static const List<String> _mobilePrimaryTabIds = [
    'vault',
    'terminal',
    'sftp',
    'switchboard',
  ];

  String _selectedTabId = 'vault';
  String _defaultTabId = 'vault';
  List<ViewTabDef> _tabs = [];
  bool _startupRouteResolved = false;
  bool _userSelectedTab = false;

  // Mobile (< 720px) active terminal hides bottom NavigationBar
  bool _activeMobileTerminal = false;

  // Host-centric routing state
  int? _terminalInitialShellId;
  String? _terminalInitialHost;
  int _terminalInstanceCounter = 0;
  String? _focusedSftpHost;
  String _focusedSftpPath = '.';
  String? _focusedTunnelHost;
  int _switchboardInstanceCounter = 0;

  // In-app update state
  UpdateCheckResult? _updateStatus;
  bool _checkingUpdate = false;
  bool _isUpdating = false;
  double _updateProgress = 0.0;
  String _updateProgressText = '';
  bool _updateInstalled = false; // staged, restart pending (Android installer, or restart failed)
  String? _updateError;

  // The daemon keeps running across app updates, so its fixes need a restart.
  bool _daemonBannerDismissed = false;
  bool _restartingDaemon = false;

  // Background update checks: every [_updateInterval] look for a newer build and,
  // if there is one, offer it in a banner. Nothing is downloaded until the user
  // clicks "Update & restart" (builds land several times a day and are small).
  static const Duration _updateInterval = Duration(minutes: 15);
  Timer? _updateTimer;

  @override
  void initState() {
    super.initState();
    _loadTabConfig();
    _connectDaemon();
    // Folder pairs marked "keep syncing" run in the background.
    SyncPairs.instance.start(_client);

    // Background process: poll status and background tasks periodically
    _poller = Timer.periodic(const Duration(seconds: 3), (_) {
      _pollStatus();
    });

    // Check Tailnet release server for in-app updates, now and periodically
    UpdateService.cleanupPreviousUpdate();
    _backgroundCheck();
    _updateTimer = Timer.periodic(_updateInterval, (_) => _backgroundCheck());
  }

  /// Only checks; keeps checking, so a newer build replaces the one offered.
  Future<void> _backgroundCheck() async {
    if (_checkingUpdate || _isUpdating || _updateInstalled) return;
    _checkingUpdate = true;
    try {
      final res = await UpdateService.checkForUpdates();
      if (mounted) setState(() => _updateStatus = res);
    } catch (e) {
      debugPrint('Background update check failed: $e');
    } finally {
      _checkingUpdate = false;
    }
  }

  /// Downloads, verifies and installs [target], then restarts into it. On Android
  /// the system installer takes over instead. [refresh] also repaints a dialog.
  Future<void> _installUpdate(ArtifactDef target, {String? server, void Function()? refresh}) async {
    if (_isUpdating) return;
    void update(void Function() f) {
      if (mounted) setState(f);
      refresh?.call();
    }

    update(() {
      _isUpdating = true;
      _updateError = null;
      _updateProgress = 0.0;
      _updateProgressText = 'Starting download...';
    });
    try {
      await UpdateService.applyUpdate(
        artifact: target,
        customServerUrl: server,
        onProgress: (pct, text) => update(() {
          _updateProgress = pct;
          _updateProgressText = text;
        }),
      );
      update(() {
        _updateProgressText = 'Restarting...';
        _updateInstalled = true;
      });
      if (UpdateService.installKind != 'apk') await UpdateService.restartApp();
    } catch (e) {
      update(() => _updateError = '$e');
      rethrow;
    } finally {
      update(() => _isUpdating = false);
    }
  }

  /// The running daemon is from another build than this app (dev builds excepted).
  bool get _daemonOutdated {
    final st = _daemonStatus;
    if (st == null || _daemonBannerDismissed || UpdateService.buildNumber == 'dev') return false;
    return st.build != UpdateService.fullVersion;
  }

  Future<void> _restartDaemon() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restart the daemon?'),
        content: const Text(
          'Open shells end when the daemon stops (their programs are closed). '
          'tmux sessions keep running in tmux and can be attached again.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Restart daemon')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _restartingDaemon = true);
    final oldPid = _daemonStatus?.pid;
    try {
      await _client.shutdownDaemon();
    } catch (_) {}
    // connect() is a no-op while connected, so drop the old socket first.
    await _client.disconnect();
    // Reconnect (auto-starts this app's daemon) once the old one is gone.
    for (var i = 0; i < 20 && mounted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      try {
        await _client.connect();
        final st = await _client.getStatus();
        if (st.pid != oldPid) break;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() => _restartingDaemon = false);
    await _pollStatus();
  }

  Widget _buildDaemonBanner(double fs) {
    final st = _daemonStatus!;
    final running = st.build.isEmpty ? 'an older build (v${st.version})' : 'v${st.build}';
    return Container(
      width: double.infinity,
      color: Colors.amber.withValues(alpha: 0.14),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          const Icon(Icons.dns_outlined, size: 16, color: Colors.amberAccent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _restartingDaemon
                  ? 'Restarting the daemon...'
                  : 'Daemon $running; app v${UpdateService.fullVersion}. Restart daemon to apply updates.',
              style: TextStyle(fontSize: fs, color: Colors.white),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!_restartingDaemon) ...[
            FilledButton.icon(
              icon: const Icon(Icons.restart_alt, size: 16),
              label: Text('Restart daemon', style: TextStyle(fontSize: fs)),
              style: FilledButton.styleFrom(
                backgroundColor: TermaxalApp.signatureColor,
                foregroundColor: Colors.black87,
                visualDensity: VisualDensity.compact,
              ),
              onPressed: _restartDaemon,
            ),
            IconButton(
              tooltip: 'Hide until the app restarts',
              icon: const Icon(Icons.close, size: 16, color: Colors.white54),
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _daemonBannerDismissed = true),
            ),
          ],
        ],
      ),
    );
  }

  bool get _updateBannerVisible {
    final res = _updateStatus;
    return _updateInstalled ||
        _isUpdating ||
        (res != null && res.hasUpdate && res.targetArtifact != null && res.applyBlockedReason == null);
  }

  Widget _buildUpdateBanner(double fs) {
    final res = _updateStatus;
    final target = res?.targetArtifact;
    final latest = res?.latestVersion ?? '?';
    final String text;
    if (_isUpdating) {
      text = _updateProgressText;
    } else if (_updateInstalled) {
      text = 'Update v$latest installed. Restart to run it.';
    } else if (_updateError != null) {
      text = 'Update to v$latest failed: $_updateError';
    } else {
      text = 'Update available: v${UpdateService.currentLabel} → v$latest'
          '${target != null && target.sizeHuman.isNotEmpty ? ' (${target.sizeHuman})' : ''}';
    }
    return Container(
      width: double.infinity,
      color: TermaxalApp.signatureColor.withValues(alpha: 0.18),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          const Icon(Icons.system_update, size: 16, color: TermaxalApp.signatureColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: fs, color: Colors.white),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_isUpdating)
            SizedBox(
              width: 140,
              child: LinearProgressIndicator(
                value: _updateProgress > 0 ? _updateProgress : null,
                color: TermaxalApp.signatureColor,
                backgroundColor: Colors.white12,
              ),
            )
          else
            FilledButton.icon(
              icon: Icon(_updateInstalled ? Icons.restart_alt : Icons.system_update_alt, size: 16),
              label: Text(
                _updateInstalled ? 'Restart' : (_updateError != null ? 'Retry' : 'Update & restart'),
                style: TextStyle(fontSize: fs),
              ),
              style: FilledButton.styleFrom(
                backgroundColor: TermaxalApp.signatureColor,
                foregroundColor: Colors.black87,
                visualDensity: VisualDensity.compact,
              ),
              onPressed: _updateInstalled
                  ? () => UpdateService.restartApp()
                  : () => _installUpdate(target!).catchError((Object e) => debugPrint('Update failed: $e')),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _poller?.cancel();
    _updateTimer?.cancel();
    _client.disconnect();
    super.dispose();
  }

  File _getTabsConfigFile() {
    // Android has no HOME in the app process and '.' is not writable, so
    // tab config silently never persisted there. Use the same app-files
    // home the embedded daemon gets (see TermaxalClient).
    if (Platform.isAndroid) {
      final cacheParent = Directory(Directory.systemTemp.path).parent.path;
      return File('$cacheParent/files/.config/termaxal/gui_tabs.json');
    }
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    return File('$home/.config/termaxal/gui_tabs.json');
  }

  void _loadTabConfig() {
    final defaultTabs = [
      ViewTabDef(
        id: 'vault',
        defaultTitle: 'Vault',
        iconCodePoint: Icons.security.codePoint,
      ),
      ViewTabDef(
        id: 'terminal',
        defaultTitle: 'Terminal',
        iconCodePoint: Icons.terminal.codePoint,
      ),
      ViewTabDef(
        id: 'sftp',
        defaultTitle: 'SFTP',
        iconCodePoint: Icons.folder_shared.codePoint,
      ),
      ViewTabDef(
        id: 'switchboard',
        defaultTitle: 'Switchboard',
        iconCodePoint: Icons.alt_route.codePoint,
      ),
      ViewTabDef(
        id: 'sessions',
        defaultTitle: 'Sessions',
        iconCodePoint: Icons.view_timeline_outlined.codePoint,
      ),
      ViewTabDef(
        id: 'tools',
        defaultTitle: 'Tools',
        iconCodePoint: Icons.build_circle_outlined.codePoint,
      ),
    ];

    try {
      final f = _getTabsConfigFile();
      if (f.existsSync()) {
        final content = f.readAsStringSync();
        final map = jsonDecode(content) as Map<String, dynamic>;
        final tabsJson = (map['tabs'] as List<dynamic>?) ?? [];
        if (tabsJson.isNotEmpty) {
          final loaded = tabsJson
              .map((e) => ViewTabDef.fromJson(e as Map<String, dynamic>))
              .toList();

          // Ensure all required default tabs exist
          for (final dt in defaultTabs) {
            if (!loaded.any((t) => t.id == dt.id)) {
              loaded.add(dt);
            }
          }
          _tabs = loaded;
          _defaultTabId = (map['default_tab'] as String?) ?? 'vault';
          _selectedTabId = _defaultTabId;
          return;
        }
      }
    } catch (_) {}

    _tabs = defaultTabs;
    _defaultTabId = 'vault';
    _selectedTabId = 'vault';
  }

  void _saveTabConfig() {
    try {
      final f = _getTabsConfigFile();
      f.parent.createSync(recursive: true);
      final map = {
        'default_tab': _defaultTabId,
        'tabs': _tabs.map((t) => t.toJson()).toList(),
      };
      f.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(map));
    } catch (_) {}
  }

  Future<void> _connectDaemon() async {
    setState(() {
      _connecting = true;
      _connectError = null;
    });
    try {
      await _client.connect();
      ConnectivityService.instance.initialize(_client);
      await _pollStatus();
      if (!_startupRouteResolved) {
        _startupRouteResolved = true;
        if (!_userSelectedTab) {
          try {
            final shells = await _client.listShells();
            final hasLiveShells = shells.any((s) => s.alive);
            if (mounted && hasLiveShells && !_userSelectedTab) {
              setState(() {
                _selectedTabId = 'terminal';
              });
            }
          } catch (_) {}
        }
      }
      if (!mounted) return;
      setState(() {
        _connecting = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _connectError = e.toString();
      });
    }
  }

  Future<void> _pollStatus() async {
    if (!_client.isConnected) return;
    try {
      final s = await _client.getStatus();
      if (!mounted) return;
      setState(() {
        _daemonStatus = s;
        _connectError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connectError = e.toString();
      });
    }
  }

  Future<void> _manualRefresh() async {
    setState(() {
      _isManualRefreshing = true;
    });
    if (!_client.isConnected) {
      await _connectDaemon();
    } else {
      await _pollStatus();
    }
    if (mounted) {
      setState(() {
        _isManualRefreshing = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1400),
          content: Text(
            _client.isConnected
                ? 'Workstation refreshed • Daemon active (pid ${_daemonStatus?.pid ?? 0})'
                : 'Refresh attempted: Daemon offline (${_connectError ?? "cannot connect"})',
          ),
        ),
      );
    }
  }

  void _showCustomizeTabsDialog() {
    // Clone tabs for local editing in dialog
    final localTabs = _tabs.map((t) => t.copyWith()).toList();
    String localDefault = _defaultTabId;

    final screenSize = MediaQuery.sizeOf(context);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          backgroundColor: TermaxalColors.dialog,
          // Compact screens: keep the dialog inside the viewport with the
          // actions in one row. A fixed 520-wide dialog overflowed the
          // action bar into a stacked column on phones.
          insetPadding: EdgeInsets.symmetric(
            horizontal: screenSize.width < TermaxalBreakpoints.compact ? 12 : 40,
            vertical: 24,
          ),
          title: const Row(
            children: [
              Icon(Icons.tune, color: TermaxalApp.signatureColor, size: 20),
              SizedBox(width: 8),
              // Flexible so the title ellipsizes instead of overflowing the
              // dialog on narrow screens / large text scaling.
              Expanded(
                child: Text(
                  'Customize View Tabs',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: screenSize.width < TermaxalBreakpoints.compact
                ? screenSize.width - 72
                : 520,
            height: screenSize.height < 760 ? screenSize.height * 0.55 : 440,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Drag tabs to reorder, edit labels to customize nicknames, or toggle visibility. The default view will open on launch.',
                  style: TextStyle(fontSize: 12, color: Colors.white70),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    // Short label + expanded dropdown on compact screens:
                    // label + longest tab name + Reset overflowed the
                    // 340-wide dialog content on phones.
                    Text(
                      screenSize.width < TermaxalBreakpoints.compact
                          ? 'Default:'
                          : 'Default View Tab:',
                      maxLines: 1,
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButton<String>(
                        value: localDefault,
                        isExpanded: true,
                        dropdownColor: TermaxalColors.surface,
                        items: localTabs
                            .map((t) => DropdownMenuItem(
                                  value: t.id,
                                  child: Text(
                                    t.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ))
                            .toList(),
                        onChanged: (val) {
                          if (val != null) {
                            setDialogState(() {
                              localDefault = val;
                            });
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () {
                        // Reset to defaults
                        setDialogState(() {
                          localTabs.clear();
                          localTabs.addAll([
                            ViewTabDef(id: 'vault', defaultTitle: 'Vault', iconCodePoint: Icons.security.codePoint),
                            ViewTabDef(id: 'terminal', defaultTitle: 'Terminal', iconCodePoint: Icons.terminal.codePoint),
                            ViewTabDef(id: 'sftp', defaultTitle: 'SFTP', iconCodePoint: Icons.folder_shared.codePoint),
                            ViewTabDef(id: 'switchboard', defaultTitle: 'Switchboard', iconCodePoint: Icons.alt_route.codePoint),
                            ViewTabDef(id: 'sessions', defaultTitle: 'Sessions', iconCodePoint: Icons.view_timeline_outlined.codePoint),
                            ViewTabDef(id: 'tools', defaultTitle: 'Tools', iconCodePoint: Icons.build_circle_outlined.codePoint),
                          ]);
                          localDefault = 'vault';
                        });
                      },
                      child: Text(
                        screenSize.width < TermaxalBreakpoints.compact ? 'Reset' : 'Reset Defaults',
                        style: const TextStyle(color: Colors.white54),
                      ),
                    ),
                  ],
                ),
                const Divider(color: Colors.white12, height: 20),
                Expanded(
                  child: ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: localTabs.length,
                    onReorderItem: (oldIdx, newIdx) {
                      setDialogState(() {
                        final item = localTabs.removeAt(oldIdx);
                        localTabs.insert(newIdx, item);
                      });
                    },
                    itemBuilder: (ctx, i) {
                      final tab = localTabs[i];
                      return Container(
                        key: ValueKey(tab.id),
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF141924),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.blueGrey.shade800),
                        ),
                        child: Row(
                          children: [
                            ReorderableDragStartListener(
                              index: i,
                              child: const Padding(
                                padding: EdgeInsets.all(8.0),
                                child: Icon(Icons.drag_handle, color: Colors.white38),
                              ),
                            ),
                            Icon(_iconForTabId(tab.id), size: 18, color: TermaxalApp.signatureColor),
                            const SizedBox(width: 8),
                            Expanded(
                              child: TextFormField(
                                initialValue: tab.customTitle,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: tab.defaultTitle,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                ),
                                onChanged: (val) {
                                  tab.customTitle = val;
                                },
                              ),
                            ),
                            const SizedBox(width: 8),
                            Tooltip(
                              message: tab.isVisible ? 'Hide Tab' : 'Show Tab',
                              child: Switch(
                                key: ValueKey('tab-visibility-${tab.id}'),
                                value: tab.isVisible,
                                activeThumbColor: Colors.blueAccent,
                                onChanged: (val) {
                                  // Don't allow hiding all tabs
                                  final visibleCount = localTabs.where((t) => t.isVisible).length;
                                  if (!val && visibleCount <= 1) return;
                                  setDialogState(() {
                                    tab.isVisible = val;
                                  });
                                },
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            // Reset lives in the content row below, not here: three action
            // buttons overflowed the bar into a stacked column on phones.
            TextButton(
              key: const ValueKey('customize-tabs-cancel'),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const ValueKey('customize-tabs-apply'),
              onPressed: () {
                setState(() {
                  _tabs = localTabs;
                  _defaultTabId = localDefault;
                  // If selected tab became hidden, switch to default or first visible
                  final visible = _tabs.where((t) => t.isVisible).toList();
                  if (!_tabs.firstWhere((t) => t.id == _selectedTabId, orElse: () => _tabs.first).isVisible) {
                    _selectedTabId = visible.first.id;
                  }
                });
                _saveTabConfig();
                Navigator.pop(ctx);
              },
              child: const Text('Apply Changes'),
            ),
          ],
        ),
      ),
    );
  }

  void _showUpdateDialog() {
    final initialServer = (_updateStatus?.connectionSuccess == true &&
            _updateStatus!.hostEndpoint.startsWith('http'))
        ? _updateStatus!.hostEndpoint
        : UpdateService.getServerUrl();
    final serverController = TextEditingController(text: initialServer);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          final hasUpdate = _updateStatus?.hasUpdate == true;
          final target = _updateStatus?.targetArtifact;

          Future<void> runCheck() async {
            setDialogState(() => _checkingUpdate = true);
            final res = await UpdateService.checkForUpdates(customServerUrl: serverController.text);
            if (res.connectionSuccess && res.hostEndpoint.startsWith('http')) {
              serverController.text = res.hostEndpoint;
            }
            if (mounted) {
              setState(() => _updateStatus = res);
            }
            setDialogState(() => _checkingUpdate = false);
          }

          return AlertDialog(
            backgroundColor: TermaxalColors.surfaceBar,
            title: Row(
              children: [
                const Icon(Icons.system_update, color: TermaxalApp.signatureColor),
                const SizedBox(width: 10),
                const Text('Termaxal Update & Channel Verification'),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: TermaxalApp.signatureColor,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    'v${UpdateService.currentLabel}',
                    style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.bold, fontSize: 11),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Release server (optional override):', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white70)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: serverController,
                          decoration: const InputDecoration(
                            isDense: true,
                            hintText: 'Optional: found automatically on your Tailnet',
                            border: OutlineInputBorder(),
                            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          ),
                          onChanged: (val) => UpdateService.saveServerUrl(val),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Dedicated Explicit Check & Connectivity Test Button
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      icon: _checkingUpdate
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87))
                          : const Icon(Icons.network_check, size: 18),
                      label: Text(_checkingUpdate ? 'Checking & Testing Connection...' : 'Check for Updates & Test Connection'),
                      style: FilledButton.styleFrom(
                        backgroundColor: TermaxalApp.signatureColor,
                        foregroundColor: Colors.black87,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: _checkingUpdate || _isUpdating ? null : runCheck,
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Hosting Connectivity & Update Channel Status Card
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: TermaxalColors.canvas,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _updateStatus == null
                            ? Colors.white12
                            : (_updateStatus!.connectionSuccess ? Colors.green.withValues(alpha: 0.3) : Colors.red.withValues(alpha: 0.3)),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              _updateStatus == null
                                  ? Icons.cloud_outlined
                                  : (_updateStatus!.connectionSuccess ? Icons.cloud_done : Icons.cloud_off),
                              size: 16,
                              color: _updateStatus == null
                                  ? Colors.white54
                                  : (_updateStatus!.connectionSuccess ? Colors.greenAccent : Colors.redAccent),
                            ),
                            const SizedBox(width: 8),
                            const Text('Hosting Connectivity & Channel Status', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                            const Spacer(),
                            if (_checkingUpdate)
                              const Text('Probing host...', style: TextStyle(fontSize: 11, color: Colors.blueAccent))
                            else if (_updateStatus == null)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.white10,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text('NOT TESTED YET', style: TextStyle(fontSize: 10, color: Colors.white60)),
                              )
                            else if (_updateStatus!.connectionSuccess)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.green.withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(color: Colors.greenAccent.withValues(alpha: 0.4)),
                                ),
                                child: Text(
                                  'CONNECTED (${_updateStatus!.latencyMs} ms)',
                                  style: const TextStyle(fontSize: 10, color: Colors.greenAccent, fontWeight: FontWeight.bold),
                                ),
                              )
                            else
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.red.withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(color: Colors.redAccent.withValues(alpha: 0.4)),
                                ),
                                child: const Text(
                                  'CONNECTION FAILED',
                                  style: TextStyle(fontSize: 10, color: Colors.redAccent, fontWeight: FontWeight.bold),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Host: ${_updateStatus?.hostEndpoint ?? serverController.text}',
                          style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.white70),
                        ),
                        if (_updateStatus != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Local: v${UpdateService.currentLabel}  |  Host: v${_updateStatus!.latestVersion}${_updateStatus!.channel.isNotEmpty ? " (${_updateStatus!.channel})" : ""}',
                            style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.white60),
                          ),
                        ],
                        const Divider(height: 16, color: Colors.white12),

                        // Outcome description
                        if (_updateStatus == null && !_checkingUpdate)
                          const Text(
                            'Click "Check for Updates & Test Connection" to verify whether this instance can reach your Tailnet or private release server.',
                            style: TextStyle(fontSize: 11, color: Colors.white54),
                          )
                        else if (_updateStatus != null && _updateStatus!.connectionSuccess) ...[
                          if (hasUpdate && target != null) ...[
                            Row(
                              children: [
                                const Icon(Icons.info, color: Colors.blueAccent, size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '✓ Connection verified! A newer build is available: v${UpdateService.currentLabel} → v${_updateStatus!.latestVersion}',
                                    style: const TextStyle(fontSize: 12, color: Colors.blueAccent, fontWeight: FontWeight.w500),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text('Artifact: ${target.name} (${target.sizeHuman})', style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.white70)),
                            if (target.sha256.isNotEmpty)
                              Text('SHA256: ${target.sha256.length > 20 ? "${target.sha256.substring(0, 20)}..." : target.sha256}', style: const TextStyle(fontSize: 10, fontFamily: 'monospace', color: Colors.white38)),
                          ] else ...[
                            Row(
                              children: [
                                const Icon(Icons.check_circle, color: Colors.greenAccent, size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '✓ Connection verified! Host is reachable and update channel is operational. You are already running the latest build (v${UpdateService.currentLabel}).',
                                    style: const TextStyle(fontSize: 12, color: Colors.greenAccent),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ] else if (_updateStatus != null && !_updateStatus!.connectionSuccess) ...[
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Icon(Icons.error_outline, color: Colors.redAccent, size: 16),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Cannot reach update hosting place: ${_updateStatus!.error}',
                                  style: const TextStyle(fontSize: 12, color: Colors.redAccent),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerRight,
                            child: OutlinedButton.icon(
                              icon: const Icon(Icons.troubleshoot, size: 14),
                              label: const Text('View Diagnostics & Directions', style: TextStyle(fontSize: 11)),
                              style: OutlinedButton.styleFrom(foregroundColor: Colors.amberAccent, side: const BorderSide(color: Colors.amberAccent)),
                              onPressed: () {
                                DiagnosticDialog.show(
                                  ctx,
                                  operation: 'Check for Updates & Host Connection',
                                  error: _updateStatus!.error,
                                  directions: [
                                    'Verify Tailnet release server address: currently `${serverController.text}`.',
                                    'Confirm your Tailscale VPN is running: `tailscale status`.',
                                    'If running release server on another machine, ensure it is active: `termaxal serve --bind <tailnet-ip> --port 8443`.',
                                    'If checking private GitHub releases directly: run `gh auth status` on this machine.',
                                  ],
                                  contextData: {
                                    'Host Endpoint': serverController.text,
                                    'Current Version': UpdateService.appVersion,
                                    'Probe Latency': '${_updateStatus!.latencyMs}ms',
                                  },
                                );
                              },
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  // Progress & installation status
                  if (_isUpdating) ...[
                    const SizedBox(height: 14),
                    Text(_updateProgressText, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: _updateProgress,
                      color: TermaxalApp.signatureColor,
                      backgroundColor: TermaxalColors.navIndicator,
                    ),
                  ] else if (_updateInstalled) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.green.withValues(alpha: 0.15),
                        border: Border.all(color: Colors.greenAccent.withValues(alpha: 0.3)),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.check_circle_outline, color: Colors.greenAccent),
                          const SizedBox(width: 10),
                          Expanded(child: Text('Update applied: v${UpdateService.currentLabel} → v${_updateStatus?.latestVersion ?? "?"}. Restart the app to run it.')),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (_updateInstalled)
                FilledButton.icon(
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('Restart App'),
                  style: FilledButton.styleFrom(backgroundColor: TermaxalApp.signatureColor, foregroundColor: Colors.black87),
                  onPressed: () => UpdateService.restartApp(),
                )
              else if (hasUpdate && target != null && !_isUpdating)
                FilledButton.icon(
                  icon: const Icon(Icons.download),
                  label: Text('Update & restart: v${UpdateService.currentLabel} → v${_updateStatus!.latestVersion}'),
                  style: FilledButton.styleFrom(backgroundColor: TermaxalApp.signatureColor, foregroundColor: Colors.black87),
                  onPressed: () async {
                    final resolvedServer = (_updateStatus?.connectionSuccess == true &&
                            _updateStatus!.hostEndpoint.startsWith('http'))
                        ? _updateStatus!.hostEndpoint
                        : serverController.text;
                    try {
                      await _installUpdate(target, server: resolvedServer, refresh: () => setDialogState(() {}));
                    } catch (e, st) {
                      setDialogState(() => _updateProgressText = 'Update error: $e');
                      if (ctx.mounted) {
                        DiagnosticDialog.show(
                          ctx,
                          operation: 'Software Update Download & Installation',
                          error: e,
                          stackTrace: st,
                          directions: [
                            'Verify that the release host IP is reachable on your Tailnet: run `ping <ip>` or check `tailscale status`.',
                            'Check if the release server daemon is active on the host: `termaxal serve --port 8443`.',
                            'If downloading via GitHub: run `gh auth status` to ensure you are logged into your GitHub account with access to High-Risk-Org-Space/termaxal.',
                            'Check file write permissions: verify the directory containing your AppImage or binary is writable.',
                          ],
                          contextData: {
                            'Target Artifact': target.name,
                            'Server URL': resolvedServer,
                            'App Version': UpdateService.appVersion,
                          },
                        );
                      }
                    }
                  },
                ),
              TextButton.icon(
                icon: const Icon(Icons.build_circle_outlined, size: 15, color: TermaxalApp.signatureColor),
                label: const Text('Open Tools Tab', style: TextStyle(color: TermaxalApp.signatureColor)),
                onPressed: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _selectedTabId = 'tools';
                  });
                },
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showAboutDialog() {
    final fs = minFont(context);
    showAboutDialog(
      context: context,
      applicationName: 'Termaxal',
      applicationVersion: UpdateService.appVersion,
      applicationIcon: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            colors: [Colors.blueAccent, TermaxalApp.signatureColor],
          ),
          borderRadius: BorderRadius.circular(10),
        ),
        child: const Icon(Icons.bolt, color: Colors.black87, size: 28),
      ),
      applicationLegalese: 'Copyright © 2026 Termaxal Authors. All rights reserved.\n\n'
          'Confidential and Proprietary. Not for public release.\n'
          'Third-party open-source components are subject to their respective permissive licenses (MIT, Apache-2.0, BSD-3-Clause).',
      children: [
        const SizedBox(height: 16),
        Text(
          'Unauthorized copying, distribution, or decompilation of this software is strictly prohibited.',
          style: TextStyle(fontSize: fs, color: Colors.white70),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.description_outlined, size: 16),
            label: const Text('Open source licences'),
            onPressed: () => showLicensePage(
              context: context,
              applicationName: 'Termaxal',
              applicationVersion: UpdateService.appVersion,
              applicationLegalese:
                  'Third-party open-source components are subject to their respective permissive licenses (MIT, Apache-2.0, BSD-3-Clause).',
            ),
          ),
        ),
      ],
    );
  }

  void _showDaemonDiagnostics() {
    final logPath = TermaxalClient.defaultLogPath();
    DiagnosticDialog.show(
      context,
      operation: 'Daemon IPC Connection',
      error: _connectError ?? 'termaxald background daemon is not running or unreachable.',
      directions: [
        'Start the background daemon manually: run `termaxal daemon start` or `termaxal daemon run`.',
        'Verify the daemon endpoint is reachable (default: ${TermaxalClient.describeSocketPath()}).',
        'Ensure `termaxal` binary is installed and executable in PATH or next to the AppImage.',
        'Review daemon process status: `ps aux | grep termaxal`.',
        Platform.isWindows
            ? 'Review logs: check `$logPath`.'
            : 'Review logs: check `$logPath` or systemd journal.',
      ],
      contextData: {
        'Socket Path': TermaxalClient.describeSocketPath(),
        'Log Path': logPath,
        'Connection Error': _connectError ?? 'Socket connection refused',
        'Executable': Platform.resolvedExecutable,
      },
    );
  }

  void _selectTab(String tabId) {
    setState(() {
      _userSelectedTab = true;
      if (tabId != 'terminal' && tabId != 'sessions') {
        _activeMobileTerminal = false;
      }
      _selectedTabId = tabId;
    });
  }

  void _handleActiveTerminalChanged(bool active) {
    if (!mounted || _activeMobileTerminal == active) return;
    setState(() {
      _activeMobileTerminal = active;
    });
  }

  Future<void> _openHostTerminal(String target) async {
    final trimmed = target.trim();
    if (trimmed.isEmpty) return;
    try {
      final size = MediaQuery.sizeOf(context);
      final cols = (size.width / 8.5).floor().clamp(80, 260);
      final rows = (size.height / 18.0).floor().clamp(24, 80);
      final res = await runWithAuthPrompts(
        context,
        client: _client,
        host: trimmed,
        action: (opts) => _client.openShell(
          host: trimmed,
          cols: cols,
          rows: rows,
          identity: opts.identity,
          trustHostKey: opts.trustHostKey,
          keyPassphrase: opts.keyPassphrase,
        ),
      );
      if (res == null || !mounted) return;
      final shellId = res['shell_id'] as int? ?? 0;
      setState(() {
        _userSelectedTab = true;
        _terminalInitialShellId = shellId;
        _terminalInitialHost = trimmed;
        _terminalInstanceCounter++;
        _cachedViews.remove('terminal');
        _selectedTabId = 'terminal';
      });
      _pollStatus();
    } catch (e, st) {
      if (!mounted) return;
      DiagnosticDialog.show(
        context,
        operation: 'Open Terminal ($trimmed)',
        error: e,
        stackTrace: st,
        directions: [
          'Verify the target host ($trimmed) is online and reachable.',
          'Check SSH credentials or install your key on the server.',
        ],
        contextData: {
          'Target': trimmed,
        },
      );
    }
  }

  void _openHostSftp(String host) {
    final trimmed = host.trim();
    if (trimmed.isEmpty) return;
    setState(() {
      _userSelectedTab = true;
      _activeMobileTerminal = false;
      _focusedSftpHost = trimmed;
      _focusedSftpPath = '.';
      _selectedTabId = 'sftp';
    });
  }

  void _openHostTunnels(String host) {
    final trimmed = host.trim();
    if (trimmed.isEmpty) return;
    setState(() {
      _userSelectedTab = true;
      _activeMobileTerminal = false;
      _focusedTunnelHost = trimmed;
      _selectedTabId = 'switchboard';
    });
  }

  void _showNewTunnelForHostDialog(String host) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => NewTunnelDialog(
        title: 'New Tunnel',
        initialHost: host,
        submitColor: TermaxalApp.signatureColor,
        submitForeground: Colors.black87,
        run: (v) async {
          final created = await runWithAuthPrompts(
            context,
            client: _client,
            host: v.host,
            action: (opts) => _client.tunnelUp(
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
          if (created == null || !mounted) return;
          setState(() {
            _switchboardInstanceCounter++;
            _cachedViews.remove('switchboard');
          });
          _pollStatus();
        },
        onError: (e, st, v) {
          if (!mounted) return;
          DiagnosticDialog.show(
            context,
            operation: 'Create Tunnel (${v.kind})',
            error: e,
            stackTrace: st,
            directions: [
              'Verify the target SSH host (${v.host}) is online and reachable.',
              'Check if local port (${v.localPort}) is already in use.',
            ],
            contextData: {'Host': v.host, 'Kind': v.kind},
          );
        },
      ),
    );
  }

  void _showMobileMoreSheet() {
    final fs = minFont(context);
    final secondaryTabs = _tabs
        .where((t) => t.isVisible && !_mobilePrimaryTabIds.contains(t.id))
        .toList();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: TermaxalColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: TermaxalApp.signatureColor.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                for (final tab in secondaryTabs)
                  ListTile(
                    leading: Icon(
                      _iconForTabId(tab.id),
                      color: _selectedTabId == tab.id ? Colors.blueAccent : TermaxalApp.signatureColor,
                    ),
                    title: Text(
                      tab.displayTitle,
                      style: TextStyle(
                        fontSize: fs + 2,
                        fontWeight: _selectedTabId == tab.id ? FontWeight.bold : FontWeight.w500,
                        color: _selectedTabId == tab.id ? Colors.blueAccent : Colors.white,
                      ),
                    ),
                    trailing: _selectedTabId == tab.id
                        ? const Icon(Icons.check, color: Colors.blueAccent, size: 18)
                        : null,
                    onTap: () {
                      Navigator.pop(sheetCtx);
                      _selectTab(tab.id);
                    },
                  ),
                const Divider(color: Colors.white12, height: 12),
                ListTile(
                  leading: const Icon(Icons.tune, color: TermaxalApp.signatureColor),
                  title: Text('Customize Tabs', style: TextStyle(fontSize: fs + 2, color: Colors.white)),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _showCustomizeTabsDialog();
                  },
                ),
                ListTile(
                  leading: Icon(
                    _updateStatus?.hasUpdate == true ? Icons.system_update : Icons.system_update_alt,
                    color: _updateStatus?.hasUpdate == true ? Colors.amberAccent : TermaxalApp.signatureColor,
                  ),
                  title: Text('Check for Updates', style: TextStyle(fontSize: fs + 2, color: Colors.white)),
                  trailing: _updateStatus?.hasUpdate == true
                      ? Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.amberAccent.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.5)),
                          ),
                          child: Text(
                            'v${_updateStatus!.latestVersion}',
                            style: TextStyle(fontSize: fs, color: Colors.amberAccent, fontWeight: FontWeight.bold),
                          ),
                        )
                      : null,
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _showUpdateDialog();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.info_outline, color: TermaxalApp.signatureColor),
                  title: Text('About', style: TextStyle(fontSize: fs + 2, color: Colors.white)),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _showAboutDialog();
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildOfflineBanner(double fs) {
    return Container(
      width: double.infinity,
      color: Colors.amber.shade900.withValues(alpha: 0.22),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: Row(
        children: [
          const Icon(Icons.cloud_off, size: 16, color: Colors.amberAccent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Daemon offline',
              style: TextStyle(fontSize: fs, color: Colors.white, fontWeight: FontWeight.w500),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: 'Diagnostics',
            icon: const Icon(Icons.troubleshoot, size: 18, color: Colors.amberAccent),
            visualDensity: VisualDensity.compact,
            onPressed: _showDaemonDiagnostics,
          ),
          const SizedBox(width: 4),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.amber.shade900,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              visualDensity: VisualDensity.compact,
            ),
            icon: _isManualRefreshing
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : const Icon(Icons.refresh, size: 15),
            label: Text('Retry', style: TextStyle(fontWeight: FontWeight.bold, fontSize: fs)),
            onPressed: _isManualRefreshing ? null : _manualRefresh,
          ),
        ],
      ),
    );
  }

  Widget _buildCompactStatusBadge(DaemonStatus? status, double fs) {
    final tunnels = status?.tunnels ?? 0;
    final sessions = status?.sessions.length ?? 0;
    final countSummary = formatDaemonStatusBadgeSummary(tunnels, sessions);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Tooltip(
            message:
                'Daemon online (PID ${status?.pid ?? 0}, uptime ${formatUptime(status?.uptimeSecs ?? 0)}) · Tap to refresh',
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: _isManualRefreshing ? null : _manualRefresh,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: TermaxalColors.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: TermaxalApp.signatureColor.withValues(alpha: 0.25)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.check_circle,
                      size: 12,
                      color: Colors.greenAccent,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      'Daemon online$countSummary',
                      style: TextStyle(fontSize: fs, color: TermaxalApp.signatureColor),
                    ),
                    if (_isManualRefreshing) ...[
                      const SizedBox(width: 6),
                      const SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(strokeWidth: 1.5, color: TermaxalApp.signatureColor),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  final Map<String, Widget> _cachedViews = {};

  Widget _getViewForId(String id) {
    return _cachedViews.putIfAbsent(id, () => _buildViewForId(id));
  }

  Widget _buildViewForId(String id) {
    switch (id) {
      case 'terminal':
        return TerminalScreen(
          key: ValueKey('terminal-$_terminalInstanceCounter'),
          client: _client,
          initialShellId: _terminalInitialShellId,
          initialHost: _terminalInitialHost,
          onActiveTerminalChanged: _handleActiveTerminalChanged,
          onOpenHostSftp: _openHostSftp,
          onOpenHostTunnels: _openHostTunnels,
        );
      case 'switchboard':
        return SwitchboardView(
          key: ValueKey('switchboard-$_switchboardInstanceCounter'),
          client: _client,
          onRefresh: _pollStatus,
        );
      case 'sessions':
        return ShellsView(
          client: _client,
          onActiveTerminalChanged: _handleActiveTerminalChanged,
          onOpenHostSftp: _openHostSftp,
          onOpenHostTunnels: _openHostTunnels,
        );
      case 'sftp':
        return SftpView(client: _client);
      case 'vault':
        return VaultView(
          client: _client,
          onTunnelsChanged: _pollStatus,
          initialTabIndex: 1,
          onOpenHostTerminal: _openHostTerminal,
          onOpenHostSftp: _openHostSftp,
          onOpenHostTunnels: _openHostTunnels,
        );
      case 'tools':
        return ToolsView(
          client: _client,
          onStatusRefresh: _pollStatus,
        );
      default:
        return TerminalScreen(
          key: ValueKey('terminal-$_terminalInstanceCounter'),
          client: _client,
          initialShellId: _terminalInitialShellId,
          initialHost: _terminalInitialHost,
          onActiveTerminalChanged: _handleActiveTerminalChanged,
          onOpenHostSftp: _openHostSftp,
          onOpenHostTunnels: _openHostTunnels,
        );
    }
  }

  Widget _buildTabContent(String id, double fs) {
    if (id == 'sftp' && _focusedSftpHost != null) {
      return Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: TermaxalColors.surface,
              border: Border(
                bottom: BorderSide(color: TermaxalApp.signatureColor.withValues(alpha: 0.25)),
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.folder_shared, size: 18, color: TermaxalApp.signatureColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _focusedSftpHost!,
                    style: TextStyle(fontSize: fs, fontWeight: FontWeight.w600, color: Colors.white),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.swap_horiz, size: 16, color: TermaxalApp.signatureColor),
                  label: Text('Switch Host', style: TextStyle(fontSize: fs, color: TermaxalApp.signatureColor)),
                  onPressed: () => setState(() => _focusedSftpHost = null),
                ),
              ],
            ),
          ),
          Expanded(
            child: FileBrowser(
              key: ValueKey('focused-sftp-$_focusedSftpHost'),
              client: _client,
              host: _focusedSftpHost!,
              path: _focusedSftpPath,
              onPathChanged: (p) => _focusedSftpPath = p,
            ),
          ),
        ],
      );
    }

    if (id == 'switchboard' && _focusedTunnelHost != null) {
      return Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: TermaxalColors.surface,
              border: Border(
                bottom: BorderSide(color: TermaxalApp.signatureColor.withValues(alpha: 0.25)),
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.alt_route, size: 18, color: TermaxalApp.signatureColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _focusedTunnelHost!,
                    style: TextStyle(fontSize: fs, fontWeight: FontWeight.w600, color: Colors.white),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.add, size: 16),
                  label: Text('New Tunnel', style: TextStyle(fontSize: fs)),
                  style: FilledButton.styleFrom(
                    backgroundColor: TermaxalApp.signatureColor,
                    foregroundColor: Colors.black87,
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _showNewTunnelForHostDialog(_focusedTunnelHost!),
                ),
                IconButton(
                  tooltip: 'Clear host focus',
                  icon: const Icon(Icons.close, size: 18, color: Colors.white54),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _focusedTunnelHost = null),
                ),
              ],
            ),
          ),
          Expanded(child: _getViewForId('switchboard')),
        ],
      );
    }

    return _getViewForId(id);
  }

  ViewTabDef _tabById(String id) {
    return _tabs.firstWhere((t) => t.id == id, orElse: () => _tabs.first);
  }

  @override
  Widget build(BuildContext context) {
    final status = _daemonStatus;
    final isConnected = _client.isConnected && _connectError == null;
    final fs = minFont(context);

    // Visible tabs for Desktop NavigationRail (all 6 by default)
    final visibleTabs = _tabs.where((t) => t.isVisible).toList();
    if (visibleTabs.isEmpty) {
      visibleTabs.add(_tabs.first);
    }

    int desktopRailIndex = visibleTabs.indexWhere((t) => t.id == _selectedTabId);
    if (desktopRailIndex == -1) {
      desktopRailIndex = 0;
    }

    final isMobile = Platform.isAndroid || Platform.isIOS;
    final isCompact = MediaQuery.sizeOf(context).width < TermaxalBreakpoints.compact;
    final hideMobileNav = _activeMobileTerminal &&
        (_selectedTabId == 'terminal' || _selectedTabId == 'sessions');
    final showMobileNavBar = isCompact && !hideMobileNav;

    // Compact bar shows the visible primary tabs plus More; hidden tabs
    // must actually disappear here, not just in the desktop rail.
    final primaryMobileIds = _mobilePrimaryTabIds
        .where((id) => _tabById(id).isVisible)
        .toList();
    if (primaryMobileIds.isEmpty) {
      // NavigationBar needs at least two destinations (tab + More).
      primaryMobileIds.add(visibleTabs.first.id);
    }
    final primaryMobileIndex = primaryMobileIds.indexOf(_selectedTabId);
    final mobileSelectedIndex =
        primaryMobileIndex >= 0 ? primaryMobileIndex : primaryMobileIds.length;

    final stackIndex = _tabs.indexWhere((t) => t.id == _selectedTabId).clamp(0, _tabs.length - 1);
    final hasExpandedBanner = _updateBannerVisible || _daemonOutdated || !isConnected;

    return Scaffold(
      backgroundColor: TermaxalColors.canvas,
      bottomNavigationBar: showMobileNavBar
          ? NavigationBarTheme(
              data: NavigationBarThemeData(
                backgroundColor: TermaxalColors.navBar,
                indicatorColor: TermaxalColors.navIndicator,
                height: 64,
                labelTextStyle: WidgetStateProperty.resolveWith((states) {
                  final selected = states.contains(WidgetState.selected);
                  return TextStyle(
                    fontSize: fs,
                    fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                    color: selected ? Colors.blueAccent : TermaxalApp.signatureColor,
                  );
                }),
              ),
              child: NavigationBar(
                selectedIndex: mobileSelectedIndex,
                onDestinationSelected: (idx) {
                  if (idx < primaryMobileIds.length) {
                    _selectTab(primaryMobileIds[idx]);
                  } else {
                    _showMobileMoreSheet();
                  }
                },
                destinations: [
                  for (final id in primaryMobileIds)
                    NavigationDestination(
                      icon: Icon(_iconForTabId(id), color: TermaxalApp.signatureColor),
                      selectedIcon: Icon(_iconForTabId(id), color: Colors.blueAccent),
                      label: () {
                        final tab = _tabById(id);
                        if (tab.customTitle.isNotEmpty) return tab.customTitle;
                        return id == 'vault' ? 'Hosts' : tab.defaultTitle;
                      }(),
                    ),
                  NavigationDestination(
                    icon: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        const Icon(Icons.more_horiz, color: TermaxalApp.signatureColor),
                        if (_updateStatus?.hasUpdate == true)
                          const Positioned(
                            right: -4,
                            top: -4,
                            child: UpdateAlertBadge(),
                          ),
                      ],
                    ),
                    selectedIcon: const Icon(Icons.more_horiz, color: Colors.blueAccent),
                    label: 'More',
                  ),
                ],
              ),
            )
          : null,
      body: SafeArea(
        top: isMobile,
        bottom: isMobile && !showMobileNavBar,
        left: isMobile,
        right: isMobile,
        minimum: isMobile ? const EdgeInsets.only(top: 12) : EdgeInsets.zero,
        child: Row(
          children: [
            if (!isCompact) ...[
              // Left NavigationRail sidebar (all 6 destinations on desktop >= 720px)
              NavigationRail(
                backgroundColor: TermaxalColors.navBar,
                minWidth: 92,
                selectedIndex: desktopRailIndex,
                indicatorColor: TermaxalColors.navIndicator,
                selectedIconTheme: const IconThemeData(color: Colors.blueAccent),
                unselectedIconTheme: const IconThemeData(color: TermaxalApp.signatureColor),
                selectedLabelTextStyle: TextStyle(
                  color: Colors.blueAccent,
                  fontWeight: FontWeight.bold,
                  fontSize: fs,
                ),
                unselectedLabelTextStyle: TextStyle(
                  color: TermaxalApp.signatureColor,
                  fontSize: fs,
                ),
                onDestinationSelected: (idx) {
                  _selectTab(visibleTabs[idx].id);
                },
                labelType: NavigationRailLabelType.all,
                leading: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12.0),
                  child: Column(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            colors: [Colors.blueAccent, TermaxalApp.signatureColor],
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.bolt, color: Colors.black87, size: 28),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'TERMAXAL',
                        style: TextStyle(
                          fontSize: fs,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 0.8,
                          color: Colors.white70,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Tooltip(
                        message: 'Customize View Tabs',
                        child: IconButton(
                          icon: const Icon(Icons.tune, size: 18, color: TermaxalApp.signatureColor),
                          onPressed: _showCustomizeTabsDialog,
                        ),
                      ),
                    ],
                  ),
                ),
                trailing: Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 16.0),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // In-app Tailnet Software Update
                            Tooltip(
                              message: _updateInstalled
                                  ? 'Restart to update (v${_updateStatus?.latestVersion ?? "?"})'
                                  : _updateStatus?.hasUpdate == true
                                      ? (_isUpdating
                                          ? 'Downloading update (v${_updateStatus!.latestVersion})...'
                                          : 'Update Available (v${_updateStatus!.latestVersion})')
                                      : 'Check for Updates',
                              child: Stack(
                                alignment: Alignment.topRight,
                                children: [
                                  IconButton(
                                    icon: Icon(
                                      _updateStatus?.hasUpdate == true ? Icons.system_update : Icons.system_update_alt,
                                      size: 20,
                                      color: _updateStatus?.hasUpdate == true
                                          ? Colors.amberAccent
                                          : TermaxalApp.signatureColor,
                                    ),
                                    onPressed: _showUpdateDialog,
                                  ),
                                  if (_updateStatus?.hasUpdate == true)
                                    const Positioned(
                                      right: 4,
                                      top: 4,
                                      child: UpdateAlertBadge(),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            Tooltip(
                              message: 'About & Legal Notices',
                              child: IconButton(
                                icon: const Icon(Icons.info_outline, size: 20, color: Colors.blueGrey),
                                onPressed: _showAboutDialog,
                              ),
                            ),
                            const SizedBox(height: 8),
                            // Background Connectivity Ping & Latency Pill
                            ValueListenableBuilder<int?>(
                              valueListenable: ConnectivityService.instance.latencyMsNotifier,
                              builder: (ctx, latency, _) {
                                final quality = ConnectivityService.instance.currentQuality;

                                return Tooltip(
                                  message: latency != null
                                      ? 'Background Ping: ${latency}ms (${quality.name})\nTap to ping immediately'
                                      : 'Background Connectivity Ping (Idle)',
                                  child: InkWell(
                                    onTap: () => ConnectivityService.instance.pingNow(),
                                    child: LatencyStatusPill(
                                      latencyMs: latency,
                                      quality: quality,
                                      fontSize: fs,
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 8),
                            Tooltip(
                              message: isConnected
                                  ? 'Daemon: ${status?.socket ?? "connected"} (pid ${status?.pid ?? 0}) • Click to refresh'
                                  : 'Daemon disconnected (${_connectError ?? "offline"}). Click for diagnostics.',
                              child: InkWell(
                                onTap: () {
                                  if (!isConnected) {
                                    _showDaemonDiagnostics();
                                  } else {
                                    _manualRefresh();
                                  }
                                },
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(
                                        color: isConnected
                                            ? Colors.greenAccent.withValues(alpha: 0.1)
                                            : Colors.redAccent.withValues(alpha: 0.1),
                                        shape: BoxShape.circle,
                                      ),
                                      child: Icon(
                                        isConnected ? Icons.cloud_done : Icons.cloud_off,
                                        size: 20,
                                        color: isConnected ? Colors.greenAccent : Colors.redAccent,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      isConnected ? 'Online' : 'Offline',
                                      style: TextStyle(
                                        fontSize: fs,
                                        fontWeight: FontWeight.w600,
                                        color: isConnected ? Colors.greenAccent : Colors.redAccent,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                destinations: visibleTabs.map((tab) {
                  return NavigationRailDestination(
                    icon: Icon(_iconForTabId(tab.id), color: TermaxalApp.signatureColor),
                    selectedIcon: Icon(
                      _iconForTabId(tab.id),
                      color: Colors.blueAccent,
                    ),
                    label: Text(tab.displayTitle),
                  );
                }).toList(),
              ),
              const VerticalDivider(thickness: 1, width: 1, color: TermaxalColors.dialog),
            ],
            // Main View Content with Compact Top Chrome
            Expanded(
              child: Column(
                children: [
                  if (_updateBannerVisible) _buildUpdateBanner(fs),
                  if (_daemonOutdated) _buildDaemonBanner(fs),
                  if (!isConnected) _buildOfflineBanner(fs),
                  if (!hasExpandedBanner && !(isCompact && hideMobileNav))
                    _buildCompactStatusBadge(status, fs),

                  // Active View Content (Preserves live view states, scroll positions, and probe results)
                  Expanded(
                    child: KeepMountedStack(
                      busy: _connecting,
                      index: stackIndex,
                      children: [
                        for (var i = 0; i < _tabs.length; i++)
                          // Hidden tabs stay mounted; TickerMode lets the
                          // switchboard know to pause its polling.
                          if (_tabs[i].id == 'switchboard')
                            TickerMode(
                              enabled: i == stackIndex,
                              child: _buildTabContent(_tabs[i].id, fs),
                            )
                          else
                            _buildTabContent(_tabs[i].id, fs),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
