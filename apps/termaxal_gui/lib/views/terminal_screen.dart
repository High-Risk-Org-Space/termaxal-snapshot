import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../models/models.dart';
import '../services/connectivity_service.dart';
import '../services/entity_detector.dart';
import '../services/ipc_client.dart';
import '../services/terminal_export.dart';
import '../services/terminal_input.dart';
import '../services/terminal_preferences_service.dart';
import '../services/terminal_stream.dart';
import '../services/tmux_fill.dart';
import 'package:url_launcher/url_launcher.dart';
import 'terminal_toolkit.dart';
import 'transfer_panel.dart' show minFont;
import '../services/update_service.dart';
import '../theme/tokens.dart';
import 'entity_bar.dart';
import 'file_browser.dart';
import 'handoff_dialog.dart';
import 'save_report.dart';
import 'snippet_palette.dart';
import 'terminal_wheel.dart';
import 'tmux_toolbar.dart';
import 'trackpad_widget.dart';
import '../widgets/status_indicator.dart';

part 'terminal_screen/zoom.dart';
part 'terminal_screen/selection.dart';
part 'terminal_screen/tab_menu.dart';

class TerminalTab {
  final int shellId;
  final String host;
  final Terminal terminal;
  final TerminalStreamSession session;
  final SessionEntityTracker tracker;
  final TransformationController transformController;

  /// The tab's TerminalView, for mapping wheel positions to cells.
  final GlobalKey<TerminalViewState> viewKey = GlobalKey<TerminalViewState>();
  final TerminalController terminalController;
  final ScrollController scrollController;
  final FocusNode focusNode;
  bool isScrolledUp = false;
  String cwd;
  int? customCols;
  int? customRows;
  String? customTitle;

  /// Another client (e.g. a local terminal running `termaxal shell attach`) was already
  /// attached, so this tab keeps the shell's existing PTY size instead of imposing its
  /// own, scales the font to fit, and follows that client's resizes.
  bool followShellSize = false;

  /// Following because the shell runs a tmux client whose session is also attached
  /// from a terminal outside Termaxal (see [ShellInfo.tmuxPeerCols]). Unlike a
  /// `shell attach` client, that terminal doesn't own this PTY, so this tab sizes the
  /// PTY like it; tmux then draws the same window for both instead of clipping one.
  bool followTmuxPeer = false;

  /// The shell's tmux session is attached from such a terminal (last poll).
  bool tmuxPeerPresent = false;

  /// That terminal's size (last poll).
  ({int cols, int rows})? tmuxPeerSize;

  /// Take over instead: this view is its own tmux client sized to its window, and
  /// tmux sizes the window for whichever client was resized or used last.
  bool tmuxTakeOver = TerminalPreferencesService.tmuxTakeOver;

  /// True until the attach logic has decided between fitting the window and keeping
  /// the shell's existing size; view-driven resizes are not sent to the PTY meanwhile.
  bool sizePending = true;

  /// When this tab's own stream was opened, and whether the daemon has been seen
  /// counting it. Until then a client count of 1 means "only the other terminal",
  /// not "only us", so sizing must not be taken back yet.
  DateTime? streamOpenedAt;
  bool ownStreamSeen = false;

  /// Sized to the tmux window on screen (see [tmuxFitSize]): tmux filled part of
  /// this view with dots because another client sets the window's size and the
  /// daemon can't follow that client itself (tmux on an SSH host, or several
  /// other clients). The PTY gets the window's size, so tmux draws it whole.
  ({int cols, int rows})? tmuxWindowFit;

  /// The tmux peer size (daemon poll) when [tmuxWindowFit] was taken; a change
  /// there means the window may have changed, so following starts over.
  ({int cols, int rows})? tmuxWindowFitPeer;

  /// Debounces the screen check for tmux fill after output.
  Timer? tmuxFillTimer;

  /// OSC 8 hyperlinks the shell printed.
  late final HyperlinkTracker hyperlinks = HyperlinkTracker(terminal);

  /// The link under the mouse, shown in a hint at the bottom.
  TerminalLink? hoverLink;

  /// The find bar is open.
  bool findOpen = false;

  /// The last text selected here, pasted by a middle click.
  String? lastSelection;

  String get title => customTitle ?? '#$shellId $host';

  TerminalTab({
    required this.shellId,
    required this.host,
    required this.terminal,
    required this.session,
    required this.tracker,
    this.cwd = '.',
    this.customCols,
    this.customRows,
    this.customTitle,
    TerminalController? terminalController,
    ScrollController? scrollController,
    FocusNode? focusNode,
    TransformationController? transformController,
  })  : terminalController = terminalController ?? TerminalController(),
        scrollController = scrollController ?? ScrollController(),
        focusNode = focusNode ?? FocusNode(),
        transformController = transformController ?? TransformationController();
}

class TerminalScreen extends StatefulWidget {
  final TermaxalClient client;
  final int? initialShellId;
  final String? initialHost;
  final ValueChanged<bool>? onActiveTerminalChanged;
  final void Function(String host)? onOpenHostSftp;
  final void Function(String host)? onOpenHostTunnels;

  const TerminalScreen({
    super.key,
    required this.client,
    this.initialShellId,
    this.initialHost,
    this.onActiveTerminalChanged,
    this.onOpenHostSftp,
    this.onOpenHostTunnels,
  });

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen>
    with _TerminalScreenZoom, _TerminalScreenTabMenu {
  static const Color _signatureColor = TermaxalColors.signature;

  @override
  final List<TerminalTab> _tabs = [];
  int _activeTabIndex = 0;
  bool _lastReportedActiveMobile = false;
  bool _mobileNavExited = false;

  // Virtual on-screen modifier keys bar (Ctrl/Alt/Esc/Arrows)
  bool _virtualBarVisible = TerminalPreferencesService.isVirtualBarVisible();

  // Sticky modifiers: 0 = off, 1 = armed (single key), 2 = locked (persistent).
  // Every tab's terminal applies them to the next key, typed or tapped.
  final ModifierLatch _latch = ModifierLatch();
  int get _ctrlState => _latch.ctrl;
  int get _altState => _latch.alt;

  // Toolbars & overlays
  bool _drawerOpen = false;
  bool _trackpadOpen = false;
  bool _tmuxToolbarOpen = false;
  final bool _entityBarOpen = true;

  // SFTP Drawer state
  double _drawerWidth = 380;

  // Polls shell sizes for tabs that follow another client's terminal size
  Timer? _shellSizeTimer;

  // Set while dispose() closes the sessions, whose disconnect callbacks would
  // otherwise look up the ScaffoldMessenger of a widget being torn down.
  bool _disposing = false;

  @override
  void initState() {
    super.initState();
    _shellSizeTimer = Timer.periodic(const Duration(seconds: 1), (_) => _syncFollowedShellSizes());
    _virtualBarVisible = TerminalPreferencesService.isVirtualBarVisible();
    _latch.addListener(_onLatchChanged);
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
    if (widget.initialShellId != null && widget.initialHost != null) {
      _attachTab(widget.initialShellId!, widget.initialHost!);
    } else {
      _loadExistingShells();
    }
  }

  bool _handleKeyEvent(KeyEvent event) {
    // If auto-detect is active and physical keys are pressed, we know hardware keyboard is present
    if (TerminalPreferencesService.keyboardMode == VirtualKeyboardMode.autoDetect) {
      if (_virtualBarVisible) {
        setState(() {
          _virtualBarVisible = false;
        });
      }
    }
    return false;
  }

  // Repaints the CTRL/ALT buttons when a key releases the latch (possibly mid-frame).
  void _onLatchChanged() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _disposing = true;
    if (_lastReportedActiveMobile) {
      _lastReportedActiveMobile = false;
      final cb = widget.onActiveTerminalChanged;
      if (cb != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => cb(false));
      }
    }
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    _latch.removeListener(_onLatchChanged);
    _latch.dispose();
    _shellSizeTimer?.cancel();
    for (final t in _tabs) {
      t.session.close();
      t.tmuxFillTimer?.cancel();
      t.terminalController.dispose();
      t.scrollController.dispose();
      t.focusNode.dispose();
      t.transformController.dispose();
    }
    super.dispose();
  }

  Future<void> _loadExistingShells() async {
    try {
      final shells = await widget.client.listShells();
      if (shells.isNotEmpty) {
        final active = shells.firstWhere((s) => s.alive, orElse: () => shells.first);
        _attachTab(active.id, active.host);
      }
    } catch (_) {}
  }

  int get _defaultCols {
    if (_tabs.isNotEmpty) {
      final cur = _tabs[_activeTabIndex.clamp(0, _tabs.length - 1)];
      if (cur.terminal.viewWidth > 20) return cur.terminal.viewWidth;
    }
    final screenWidth = MediaQuery.of(context).size.width;
    if (screenWidth > 300) {
      final estimated = (screenWidth / 8.5).floor();
      return estimated.clamp(80, 260);
    }
    return 80;
  }

  int get _defaultRows {
    if (_tabs.isNotEmpty) {
      final cur = _tabs[_activeTabIndex.clamp(0, _tabs.length - 1)];
      if (cur.terminal.viewHeight > 10) return cur.terminal.viewHeight;
    }
    final screenHeight = MediaQuery.of(context).size.height;
    if (screenHeight > 200) {
      final estimated = (screenHeight / 18.0).floor();
      return estimated.clamp(24, 80);
    }
    return 24;
  }

  void _attachTab(int shellId, String host) {
    final terminal = TermaxalTerminal(
      maxLines: 10000,
      platform: TermaxalTerminal.hostPlatform,
      latch: _latch,
      reflowEnabled: false, // Prevents destructive reflow/status bar duplication on resize
      mouseHandler: const WheelReportFix(),
    );
    final tracker = SessionEntityTracker();
    final terminalController = TerminalController();
    final scrollController = ScrollController();
    final focusNode = FocusNode();

    late TerminalTab tab;
    final session = TerminalStreamSession(
      shellId: shellId,
      host: host,
      terminal: terminal,
      onCwdChange: (newCwd) {
        if (!mounted) return;
        // The drawer's file browser follows tab.cwd.
        setState(() {
          tab.cwd = newCwd;
        });
      },
      onData: (chunk) {
        if (!mounted) return;
        tab.tracker.ingest(chunk);
        _scheduleTmuxFillCheck(tab);
        // Refresh entity bar if new actionable entities found
        setState(() {});
      },
      onDisconnect: () {
        if (!mounted || _disposing) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Session #$shellId ($host) disconnected')),
        );
      },
    );

    tab = TerminalTab(
      shellId: shellId,
      host: host,
      terminal: terminal,
      session: session,
      tracker: tracker,
      terminalController: terminalController,
      scrollController: scrollController,
      focusNode: focusNode,
    );

    session.onSizeNotice = (cols, rows) => _onShellResized(tab, cols, rows);
    // A tmux-peer follower is still the only terminal of its own tmux client, so it
    // must keep answering that client's queries.
    session.isViewerOnly = () => tab.followShellSize && !tab.followTmuxPeer && tab.tmuxWindowFit == null;
    terminal.onPrivateOSC = (code, args) {
      if (code == '8') {
        tab.hyperlinks.handle(args);
      } else if (code == '52') {
        _onClipboardEscape(tab, args);
      }
    };
    // Taking over means typing here hands tmux this window's size again.
    session.onUserInput = () {
      if (tab.tmuxTakeOver && tab.tmuxWindowFit != null) _clearTmuxWindowFit(tab);
    };

    // Track scroll offset locally to show instant "Jump to Bottom" button when reading past history
    scrollController.addListener(() {
      if (!scrollController.hasClients) return;
      final maxScroll = scrollController.position.maxScrollExtent;
      final current = scrollController.offset;
      final bool scrolledUp = maxScroll > 0 && current < maxScroll - 30;
      if (scrolledUp != tab.isScrolledUp) {
        setState(() {
          tab.isScrolledUp = scrolledUp;
        });
      }
    });

    setState(() {
      _tabs.add(tab);
      _activeTabIndex = _tabs.length - 1;
      _mobileNavExited = false;
    });
    ConnectivityService.instance.setActiveHost(host);

    // Wait (briefly) for the terminal view to be laid out and tell the remote PTY the
    // real size BEFORE the history replay streams in; otherwise replayed output is
    // rendered into a default 80x24 grid and ends up as stacked, stale text.
    () async {
      // If another client (a local terminal) is already attached, its size wins:
      // adopt the shell's current grid and scale to fit instead of resizing it.
      ShellInfo? existing;
      try {
        final shells = await widget.client.listShells();
        for (final s in shells) {
          if (s.id == shellId) existing = s;
        }
      } catch (_) {}
      if (!mounted) return;
      if (existing != null && existing.attachedClients > 0 && existing.cols > 0 && existing.rows > 0) {
        final info = existing;
        setState(() {
          tab.followShellSize = true;
          tab.customCols = info.cols;
          tab.customRows = info.rows;
        });
        _resizeGrid(tab, info.cols, info.rows);
        session.markSized(info.cols, info.rows);
        tab.sizePending = false;
        await session.connect();
        tab.streamOpenedAt = DateTime.now();
        return;
      }
      // Nobody else attached here, but the shell's tmux session is shared with a
      // terminal outside Termaxal: size the PTY like that terminal before replaying.
      if (existing != null) tab.tmuxPeerPresent = existing.hasTmuxPeer;
      if (existing != null && existing.attachedClients == 0 && existing.hasTmuxPeer && !tab.tmuxTakeOver) {
        final cols = existing.tmuxPeerCols!, rows = existing.tmuxPeerRows!;
        setState(() {
          tab.followShellSize = true;
          tab.followTmuxPeer = true;
          tab.customCols = cols;
          tab.customRows = rows;
        });
        _resizeGrid(tab, cols, rows);
        try {
          await widget.client.call('shell.resize', {'shell_id': shellId, 'cols': cols, 'rows': rows});
        } catch (_) {}
        session.markSized(cols, rows);
        tab.sizePending = false;
        await session.connect();
        tab.streamOpenedAt = DateTime.now();
        return;
      }

      for (var i = 0; i < 40 && terminal.viewWidth <= 0; i++) {
        await Future.delayed(const Duration(milliseconds: 25));
      }
      tab.sizePending = false;
      if (terminal.viewWidth > 0 && terminal.viewHeight > 0) {
        try {
          await widget.client.call('shell.resize', {
            'shell_id': shellId,
            'cols': terminal.viewWidth,
            'rows': terminal.viewHeight,
          });
        } catch (_) {}
        session.markSized(terminal.viewWidth, terminal.viewHeight);
      }
      await session.connect();
      tab.streamOpenedAt = DateTime.now();
    }();

    terminal.onResize = (width, height, pixelWidth, pixelHeight) {
      if (tab.sizePending) return;
      if (tab.customCols == null && tab.customRows == null) {
        session.resize(width, height, widget.client);
      }
    };
  }

  @override
  void _disconnectTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    final shellId = tab.shellId;
    final host = tab.host;
    tab.tmuxFillTimer?.cancel();
    tab.hyperlinks.dispose();
    tab.session.close();
    tab.terminalController.dispose();
    tab.scrollController.dispose();
    tab.focusNode.dispose();
    tab.transformController.dispose();

    setState(() {
      _tabs.removeAt(index);
      if (_activeTabIndex >= _tabs.length) {
        _activeTabIndex = _tabs.length - 1;
      }
    });
    if (_tabs.isEmpty) {
      _setActiveMobileTerminalNow(false);
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Disconnected tab #$shellId ($host). Process remains active in background daemon.'),
          action: SnackBarAction(
            label: 'Re-attach',
            textColor: Colors.cyanAccent,
            onPressed: () => _attachTab(shellId, host),
          ),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _terminateTabSession(int index) async {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    final shellId = tab.shellId;
    final host = tab.host;

    try {
      await widget.client.killShell(shellId);
      tab.session.close();
      tab.terminalController.dispose();
      tab.scrollController.dispose();
      tab.focusNode.dispose();
      tab.transformController.dispose();
      setState(() {
        _tabs.removeAt(index);
        if (_activeTabIndex >= _tabs.length) {
          _activeTabIndex = _tabs.length - 1;
        }
      });
      if (_tabs.isEmpty) {
        _setActiveMobileTerminalNow(false);
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Terminated shell process #$shellId ($host). Process destroyed.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to terminate shell #$shellId: $e')),
        );
      }
    }
  }

  @override
  void _confirmCloseTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];

    // If user preference is to always disconnect without asking:
    if (TerminalPreferencesService.tabCloseAction == TabCloseAction.disconnect) {
      _disconnectTab(index);
      return;
    }

    bool rememberChoice = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          backgroundColor: TermaxalColors.dialog,
          title: Row(
            children: [
              const Icon(Icons.help_outline, color: Colors.cyanAccent, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text('Close Session #${tab.shellId} (${tab.host})', style: const TextStyle(fontSize: 16)),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'How would you like to handle this shell session?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.cyanAccent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.2)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.link_off, size: 16, color: Colors.cyanAccent),
                        SizedBox(width: 6),
                        Text('Disconnect & Detach (Recommended)', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.cyanAccent, fontSize: 12)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Detaches this view. The shell process (${tab.host}) and any running background tasks (servers, compilers, tmux) will CONTINUE running in the termaxald daemon. You can reconnect anytime.',
                      style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.redAccent.withValues(alpha: 0.2)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
                        SizedBox(width: 6),
                        Text('Terminate Process (Permanent)', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.redAccent, fontSize: 12)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Sends a termination signal (SIGHUP/SIGKILL) to forcibly stop the process. Any running child jobs will be killed immediately.',
                      style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: rememberChoice,
                title: const Text('Always disconnect when clicking X (do not ask again)', style: TextStyle(fontSize: 11, color: Colors.white60)),
                onChanged: (val) => setDialogState(() => rememberChoice = val ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
              label: const Text('Terminate Process', style: TextStyle(color: Colors.redAccent)),
              onPressed: () async {
                Navigator.pop(ctx);
                await _terminateTabSession(index);
              },
            ),
            FilledButton.icon(
              icon: const Icon(Icons.link_off, size: 16),
              label: const Text('Disconnect (Keep Running)'),
              onPressed: () async {
                if (rememberChoice) {
                  await TerminalPreferencesService.setTabCloseAction(TabCloseAction.disconnect);
                }
                if (ctx.mounted) Navigator.pop(ctx);
                _disconnectTab(index);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _confirmTerminateTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 22),
            const SizedBox(width: 8),
            Expanded(child: Text('Terminate Shell Process #${tab.shellId}?', style: const TextStyle(fontSize: 16))),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Are you sure you want to forcibly terminate this process (${tab.host})?',
              style: const TextStyle(fontSize: 13, color: Colors.white),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: Colors.redAccent.withValues(alpha: 0.3)),
              ),
              child: Text(
                tab.host == 'local'
                    ? 'This is a local workstation process (\$SHELL / bash). Terminating sends SIGHUP/SIGKILL to destroy this process and all running child jobs (e.g. servers, compilers).'
                    : 'This is a remote SSH shell on ${tab.host}. Terminating will close the SSH channel and destroy the remote process.',
                style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              '💡 Tip: If you only want to close this window, choose "Disconnect & Detach". The process will keep running in the termaxald daemon.',
              style: TextStyle(fontSize: 11, color: Colors.cyanAccent),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.tonal(
            onPressed: () {
              Navigator.pop(ctx);
              _disconnectTab(index);
            },
            child: const Text('Disconnect Instead'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent.shade700),
            onPressed: () async {
              Navigator.pop(ctx);
              await _terminateTabSession(index);
            },
            child: const Text('Terminate Process'),
          ),
        ],
      ),
    );
  }

  void _showLatencyAndPredictiveDialog() {
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final mode = TerminalPreferencesService.predictiveEchoMode;
          final currentLatency = ConnectivityService.instance.currentLatencyMs;
          final quality = ConnectivityService.instance.currentQuality;
          final visual = latencyStatusVisual(quality);
          final isHigh = (currentLatency ?? 0) >= 80;

          return AlertDialog(
            backgroundColor: TermaxalColors.dialog,
            title: Row(
              children: [
                Icon(
                  isHigh ? Icons.offline_bolt : Icons.network_check,
                  color: isHigh ? Colors.amberAccent : Colors.cyanAccent,
                  size: 22,
                ),
                const SizedBox(width: 8),
                const Text('Latency & Predictive Input', style: TextStyle(fontSize: 16)),
              ],
            ),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF141924),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.blueGrey.shade800),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          visual.icon,
                          size: 16,
                          color: visual.color,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Current Latency: ${currentLatency ?? "--"} ms (${quality.name.toUpperCase()})',
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                              ),
                              Text(
                                'Target: ${ConnectivityService.instance.activeHostNotifier.value ?? "termaxald daemon"}',
                                style: const TextStyle(fontSize: 11, color: Colors.white60),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.refresh, size: 16),
                          tooltip: 'Ping Now',
                          onPressed: () async {
                            await ConnectivityService.instance.pingNow();
                            setDialogState(() {});
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Speculative Text Input Simulation (Local Echo)',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'When latency is high, waiting for server echo causes typing stutter. Predictive input simulates printable text (letters, digits, space, backspace) locally in real-time, letting you edit smoothly regardless of network lag. Navigation keys (arrows, function keys) and control shortcuts are never simulated to avoid corrupting cursor state.',
                    style: TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
                  ),
                  const SizedBox(height: 12),
                  RadioGroup<PredictiveEchoMode>(
                    groupValue: mode,
                    onChanged: (val) async {
                      if (val != null) {
                        await TerminalPreferencesService.setPredictiveEchoMode(val);
                        setDialogState(() {});
                        setState(() {});
                      }
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: const [
                        RadioListTile<PredictiveEchoMode>(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text('Auto (Engage when latency >= 80ms)', style: TextStyle(fontSize: 12)),
                          subtitle: Text('Recommended. Automatically activates when connection is laggy.', style: TextStyle(fontSize: 10, color: Colors.white54)),
                          value: PredictiveEchoMode.auto,
                        ),
                        RadioListTile<PredictiveEchoMode>(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text('Always Active (Force Local Echo)', style: TextStyle(fontSize: 12)),
                          subtitle: Text('Simulates text input immediately on all connections.', style: TextStyle(fontSize: 10, color: Colors.white54)),
                          value: PredictiveEchoMode.alwaysOn,
                        ),
                        RadioListTile<PredictiveEchoMode>(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text('Disabled (Wait for Server Echo)', style: TextStyle(fontSize: 12)),
                          subtitle: Text('Traditional SSH behavior without local simulation.', style: TextStyle(fontSize: 10, color: Colors.white54)),
                          value: PredictiveEchoMode.disabled,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _launchLocalQuickShell() async {
    try {
      // Follow the existing local session (e.g. a physical terminal) rather than
      // spawning another one on every launch.
      final shellId = await widget.client.reuseOrOpenLocalShell(cols: _defaultCols, rows: _defaultRows);
      if (!mounted) return;
      final open = _tabs.indexWhere((t) => t.shellId == shellId);
      if (open >= 0) {
        setState(() => _activeTabIndex = open);
        return;
      }
      _attachTab(shellId, 'local');
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to launch local shell: $e')),
      );
    }
  }

  @override
  TerminalTab? get _activeTab {
    if (_tabs.isEmpty || _activeTabIndex < 0 || _activeTabIndex >= _tabs.length) {
      return null;
    }
    return _tabs[_activeTabIndex];
  }

  static const Map<String, TerminalKey> _namedKeys = {
    '\x1b': TerminalKey.escape,
    '\t': TerminalKey.tab,
    '\r': TerminalKey.enter,
    '\x7f': TerminalKey.backspace,
    '\x1b[A': TerminalKey.arrowUp,
    '\x1b[B': TerminalKey.arrowDown,
    '\x1b[C': TerminalKey.arrowRight,
    '\x1b[D': TerminalKey.arrowLeft,
  };

  /// A key from the on-screen bar or trackpad, typed as if on the keyboard: the
  /// terminal encodes it for the current mode (arrows are ESC O A in vim/less)
  /// and applies the sticky Ctrl/Alt.
  void _sendKey(String input) {
    final tab = _activeTab;
    if (tab == null) return;
    final key = _namedKeys[input];
    if (key != null) {
      tab.terminal.keyInput(key);
    } else {
      tab.terminal.textInput(input);
    }
  }

  void _cycleModifier(bool isCtrl) => _latch.cycle(isCtrl: isCtrl);

  void _executeCommand(String command) {
    final tab = _activeTab;
    if (tab == null) return;
    tab.session.sendInput('$command\r');
  }

  void _launchTmux(String sessionName, bool attachExisting) {
    final tab = _activeTab;
    if (tab == null) return;

    if (attachExisting) {
      tab.session.sendInput('tmux attach -t $sessionName || tmux new -s $sessionName\r');
    } else {
      tab.session.sendInput('tmux new -s $sessionName\r');
    }
  }

  void _revealPathInDrawer(String fullPath) {
    final tab = _activeTab;
    if (tab == null) return;

    final parts = fullPath.split('/');
    if (parts.length > 1) {
      parts.removeLast();
      final parentDir = parts.join('/');
      setState(() {
        tab.cwd = parentDir.isEmpty ? '/' : parentDir;
        _drawerOpen = true;
      });
    }
  }

  // --- Dimension & Scaling Controls ---

  void _showDimensionSettingsDialog() {
    final tab = _activeTab;
    if (tab == null) return;

    final colsCtrl = TextEditingController(text: (tab.customCols ?? 80).toString());
    final rowsCtrl = TextEditingController(text: (tab.customRows ?? 24).toString());

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Row(
          children: [
            Icon(Icons.aspect_ratio, color: Colors.cyanAccent, size: 20),
            SizedBox(width: 8),
            Text('Virtual Terminal Dimensions'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Lock virtual columns & rows to standard formats. When dimensions exceed the screen, pinch or drag to pan smoothly without line wrapping.',
              style: TextStyle(fontSize: 12, color: Colors.white70),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _buildDimensionPresetBtn(ctx, 'Auto-fit Screen', null, null, tab),
                _buildDimensionPresetBtn(ctx, '80 × 24 (VT100)', 80, 24, tab),
                _buildDimensionPresetBtn(ctx, '120 × 40 (Wide)', 120, 40, tab),
                _buildDimensionPresetBtn(ctx, '160 × 48 (Ultra)', 160, 48, tab),
              ],
            ),
            const SizedBox(height: 16),
            const Text('Custom Grid (Cols × Rows):', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: colsCtrl,
                    decoration: const InputDecoration(labelText: 'Columns', isDense: true),
                    keyboardType: TextInputType.number,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: rowsCtrl,
                    decoration: const InputDecoration(labelText: 'Rows', isDense: true),
                    keyboardType: TextInputType.number,
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final cols = int.tryParse(colsCtrl.text.trim());
              final rows = int.tryParse(rowsCtrl.text.trim());
              if (cols != null && rows != null && cols > 0 && rows > 0) {
                _applyDimensions(tab, cols, rows);
              }
              Navigator.pop(ctx);
            },
            child: const Text('Apply Custom Grid'),
          ),
        ],
      ),
    );
  }

  Widget _buildDimensionPresetBtn(BuildContext dialogCtx, String label, int? cols, int? rows, TerminalTab tab) {
    final isSelected = tab.customCols == cols && tab.customRows == rows;
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
        backgroundColor: isSelected ? Colors.cyanAccent.withValues(alpha: 0.2) : Colors.transparent,
        side: BorderSide(color: isSelected ? Colors.cyanAccent : Colors.white24),
        visualDensity: VisualDensity.compact,
      ),
      onPressed: () {
        Navigator.pop(dialogCtx);
        _applyDimensions(tab, cols, rows);
      },
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: isSelected ? Colors.cyanAccent : Colors.white70,
        ),
      ),
    );
  }

  void _applyDimensions(TerminalTab tab, int? cols, int? rows) {
    setState(() {
      tab.followShellSize = false;
      tab.followTmuxPeer = false;
      tab.tmuxWindowFit = null;
      tab.customCols = cols;
      tab.customRows = rows;
    });
    if (cols != null && rows != null) {
      tab.session.resize(cols, rows, widget.client);
      _resizeGrid(tab, cols, rows);
    } else {
      _refitToView(tab);
    }
  }

  /// Resizes a fixed grid the way a real terminal emulator does, re-wrapping what is
  /// already on screen. Reflow stays off for window-driven auto-fit resizes (see
  /// [_attachTab]); here the grid follows another terminal, which reflows its own
  /// content, so without it old lines stay wrapped at the previous width.
  void _resizeGrid(TerminalTab tab, int cols, int rows) {
    final terminal = tab.terminal;
    terminal.reflowEnabled = true;
    try {
      terminal.resize(cols, rows);
    } finally {
      terminal.reflowEnabled = false;
    }
  }

  /// Back to auto-fit: once the view has re-laid out at its own size, push that size
  /// to the PTY even if the view grid happens to equal the previously followed one.
  void _refitToView(TerminalTab tab) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_tabs.contains(tab)) return;
      if (tab.customCols != null || tab.terminal.viewWidth <= 0) return;
      tab.session.forgetSize();
      tab.session.resize(tab.terminal.viewWidth, tab.terminal.viewHeight, widget.client, immediate: true);
    });
  }

  /// Keeps following tabs in step with the shell's PTY size (the local terminal may be
  /// resized at any time), starts following when another client resizes a shared
  /// shell, and hands sizing back to this window once nobody else is attached.
  /// attachedClients includes this tab's own stream.
  bool _syncingShellSizes = false;
  Future<void> _syncFollowedShellSizes() async {
    if (_syncingShellSizes || _tabs.isEmpty) return;
    _syncingShellSizes = true;
    try {
      final shells = await widget.client.listShells();
      if (!mounted) return;
      final byId = {for (final s in shells) s.id: s};
      for (final tab in _tabs.toList()) {
        final info = byId[tab.shellId];
        if (info == null || tab.sizePending) continue;
        if (info.attachedClients <= 1 && _syncTmuxPeer(tab, info)) continue;
        if (info.attachedClients > 1) {
          tab.followTmuxPeer = false;
          tab.tmuxWindowFit = null;
        }
        if (!tab.followShellSize) {
          if (info.attachedClients > 1) _onShellResized(tab, info.cols, info.rows);
          continue;
        }
        if (info.attachedClients > 1) tab.ownStreamSeen = true;
        final opened = tab.streamOpenedAt;
        final ownStreamCounted = tab.ownStreamSeen ||
            (opened != null && DateTime.now().difference(opened) > const Duration(seconds: 3));
        if (info.attachedClients <= 1 && !ownStreamCounted) continue;
        if (info.attachedClients <= 1) {
          setState(() {
            tab.followShellSize = false;
            tab.customCols = null;
            tab.customRows = null;
          });
          _refitToView(tab);
        } else {
          _onShellResized(tab, info.cols, info.rows);
        }
      }
    } catch (_) {
      // Daemon briefly unreachable; try again on the next tick.
    } finally {
      _syncingShellSizes = false;
    }
  }

  /// Follows a tmux peer (see [TerminalTab.followTmuxPeer]): adopts its size for the
  /// grid and the PTY, and hands sizing back to the window once it is gone. Returns
  /// whether the tab is handled here. A grid the user picked by hand is left alone.
  bool _syncTmuxPeer(TerminalTab tab, ShellInfo info) {
    if (tab.tmuxPeerPresent != info.hasTmuxPeer) {
      setState(() => tab.tmuxPeerPresent = info.hasTmuxPeer);
    }
    tab.tmuxPeerSize = info.hasTmuxPeer ? (cols: info.tmuxPeerCols!, rows: info.tmuxPeerRows!) : null;
    if (!tab.followShellSize && tab.customCols != null) return false;
    if (tab.tmuxWindowFit != null) {
      final peer = tab.tmuxPeerSize;
      if (peer == tab.tmuxWindowFitPeer) return true;
      // The other client changed: start over from its size (or this window's).
      setState(() {
        tab.tmuxWindowFit = null;
        tab.tmuxWindowFitPeer = null;
      });
      if (peer == null) {
        setState(() {
          tab.followShellSize = false;
          tab.followTmuxPeer = false;
          tab.customCols = null;
          tab.customRows = null;
        });
        _refitToView(tab);
        return true;
      }
    }
    if (info.hasTmuxPeer && !tab.tmuxTakeOver) {
      final cols = info.tmuxPeerCols!, rows = info.tmuxPeerRows!;
      final changed = !tab.followTmuxPeer || cols != tab.customCols || rows != tab.customRows;
      if (changed) {
        setState(() {
          tab.followShellSize = true;
          tab.followTmuxPeer = true;
          tab.customCols = cols;
          tab.customRows = rows;
        });
        _resizeGrid(tab, cols, rows);
      }
      if (changed || info.cols != cols || info.rows != rows) {
        tab.session.forgetSize();
        tab.session.resize(cols, rows, widget.client, immediate: true);
      }
      return true;
    }
    if (tab.followTmuxPeer) {
      setState(() {
        tab.followShellSize = false;
        tab.followTmuxPeer = false;
        tab.customCols = null;
        tab.customRows = null;
      });
      _refitToView(tab);
      return true;
    }
    return false;
  }

  /// Checks the screen for tmux's fill shortly after output settles.
  void _scheduleTmuxFillCheck(TerminalTab tab) {
    if (tab.tmuxFillTimer?.isActive ?? false) return;
    tab.tmuxFillTimer = Timer(const Duration(milliseconds: 400), () => _checkTmuxFill(tab));
  }

  /// tmux draws its window smaller than this view and fills the rest (another
  /// client sets the size): size the PTY like the window, so it fills the view.
  /// Leaving the alternate screen (tmux detached or quit) gives the view its own
  /// size back. Tabs mirroring another attached terminal, or with a grid picked by
  /// hand, are left alone.
  void _checkTmuxFill(TerminalTab tab) {
    if (!mounted || !_tabs.contains(tab) || tab.sizePending) return;
    if (tab.tmuxWindowFit != null && !tab.terminal.isUsingAltBuffer) {
      _clearTmuxWindowFit(tab);
      return;
    }
    final mirroring = tab.followShellSize && !tab.followTmuxPeer && tab.tmuxWindowFit == null;
    final handPicked = !tab.followShellSize && tab.customCols != null;
    if (mirroring || handPicked) return;
    final fit = tmuxFitSizeOf(tab.terminal);
    if (fit == null || fit.cols < 10 || fit.rows < 3) return;
    setState(() {
      if (tab.tmuxWindowFit == null) tab.tmuxWindowFitPeer = tab.tmuxPeerSize;
      tab.tmuxWindowFit = fit;
      tab.followShellSize = true;
      tab.followTmuxPeer = false;
      tab.customCols = fit.cols;
      tab.customRows = fit.rows;
    });
    _resizeGrid(tab, fit.cols, fit.rows);
    tab.session.forgetSize();
    tab.session.resize(fit.cols, fit.rows, widget.client, immediate: true);
  }

  /// Back from [TerminalTab.tmuxWindowFit] to this view's size; the poll then
  /// follows a local tmux peer again if there is one.
  void _clearTmuxWindowFit(TerminalTab tab) {
    if (tab.tmuxWindowFit == null) return;
    setState(() {
      tab.tmuxWindowFit = null;
      tab.tmuxWindowFitPeer = null;
      tab.followShellSize = false;
      tab.followTmuxPeer = false;
      tab.customCols = null;
      tab.customRows = null;
    });
    _refitToView(tab);
  }

  /// Switches a tab between following the outside tmux client and taking over with
  /// its own size; the choice also becomes the default for new tabs.
  void _setTmuxTakeOver(TerminalTab tab, bool takeOver) {
    if (tab.tmuxTakeOver == takeOver) return;
    setState(() => tab.tmuxTakeOver = takeOver);
    TerminalPreferencesService.setTmuxTakeOver(takeOver);
    if (takeOver && (tab.followTmuxPeer || tab.tmuxWindowFit != null)) {
      // Back to this window's size. tmux treats the resized client as the latest
      // one and redraws the window at its size.
      setState(() {
        tab.followShellSize = false;
        tab.followTmuxPeer = false;
        tab.tmuxWindowFit = null;
        tab.tmuxWindowFitPeer = null;
        tab.customCols = null;
        tab.customRows = null;
      });
      _refitToView(tab);
    } else if (!takeOver) {
      _syncFollowedShellSizes();
    }
  }

  /// The shell's PTY is [cols]×[rows] (from the daemon's in-band notice, or the
  /// poll as a fallback). A following tab adopts it; an auto-fit tab starts
  /// following when the size isn't one it sent itself, i.e. another attached
  /// terminal resized the shell.
  void _onShellResized(TerminalTab tab, int cols, int rows) {
    if (!mounted || cols <= 0 || rows <= 0 || tab.sizePending) return;
    final session = tab.session;
    if (tab.followShellSize) {
      if (cols == tab.customCols && rows == tab.customRows) return;
    } else {
      if (tab.customCols != null ||
          session.resizeQueued ||
          session.lastCols == null ||
          (cols == session.lastCols && rows == session.lastRows)) {
        return;
      }
      tab.followShellSize = true;
    }
    setState(() {
      tab.customCols = cols;
      tab.customRows = rows;
    });
    _resizeGrid(tab, cols, rows);
    session.markSized(cols, rows);
  }

  // Last fit, reused across the frequent rebuilds triggered by terminal output.
  @override
  (Size, int, int)? _fitKey;
  @override
  ({double fontSize, Size grid})? _fitValue;

  KeyEventResult _handleTerminalKeyEvent(TerminalTab tab, KeyEvent event) {
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    // Held keys repeat (Shift+PgUp keeps scrolling, Alt+. keeps cycling); one-off
    // actions (copy, paste, find) fire once.
    final repeat = event is KeyRepeatEvent;

    final isCtrl = HardwareKeyboard.instance.isControlPressed;
    final isMeta = HardwareKeyboard.instance.isMetaPressed;
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isAlt = HardwareKeyboard.instance.isAltPressed;
    final key = event.logicalKey;

    // 1. Smart Copy: Ctrl+C / Cmd+C
    // If text is selected: copy locally to clipboard and DO NOT send SIGINT!
    // If no text selected: return ignored so xterm sends \x03 (SIGINT) to remote process.
    // With copy-on-select the selection is already on the clipboard, so Ctrl+C
    // always interrupts (Cmd+C on a Mac still copies).
    if ((isCtrl || isMeta) && !isShift && !isAlt && key == LogicalKeyboardKey.keyC) {
      final selection = tab.terminalController.selection;
      if (selection != null && (isMeta || !TerminalPreferencesService.copyOnSelect)) {
        final text = _getFormattedSelectionText(tab.terminal, selection);
        if (text.isNotEmpty) {
          if (!repeat) _copyToClipboard(text);
          tab.terminalController.clearSelection();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored; // Sends \x03 (SIGINT)
    }

    // Explicit Copy: Ctrl+Shift+C / Cmd+Shift+C / Ctrl+Insert
    if (((isCtrl || isMeta) && isShift && key == LogicalKeyboardKey.keyC) ||
        (isCtrl && key == LogicalKeyboardKey.insert)) {
      final selection = tab.terminalController.selection;
      if (selection != null && !repeat) {
        final text = _getFormattedSelectionText(tab.terminal, selection);
        if (text.isNotEmpty) {
          _copyToClipboard(text);
          tab.terminalController.clearSelection();
        }
      }
      return KeyEventResult.handled;
    }

    // 2. Instant Local Paste: Cmd+V / Ctrl+Shift+V / Shift+Insert, and Ctrl+V on
    // Windows. Elsewhere Ctrl+V reaches the program (^V: vim block select,
    // readline quoted-insert), as in other Linux/macOS terminals.
    if ((isMeta && key == LogicalKeyboardKey.keyV) ||
        (isCtrl && key == LogicalKeyboardKey.keyV && (isShift || Platform.isWindows)) ||
        (isShift && key == LogicalKeyboardKey.insert)) {
      if (!repeat) _pasteFromClipboard(tab);
      return KeyEventResult.handled;
    }

    // Find in the scrollback: Ctrl+Shift+F / Cmd+F.
    if ((isCtrl && isShift && key == LogicalKeyboardKey.keyF) || (isMeta && !isShift && key == LogicalKeyboardKey.keyF)) {
      if (!repeat) setState(() => tab.findOpen = true);
      return KeyEventResult.handled;
    }

    // Select everything: Ctrl+Shift+A / Cmd+A.
    if ((isCtrl && isShift && key == LogicalKeyboardKey.keyA) || (isMeta && !isShift && key == LogicalKeyboardKey.keyA)) {
      if (!repeat) _selectAll(tab);
      return KeyEventResult.handled;
    }

    // 3. Screen Redraw: Ctrl+L (forces clean terminal and tmux redraw)
    if (isCtrl && !isShift && !isAlt && key == LogicalKeyboardKey.keyL) {
      tab.session.sendInput('\x0c');
      return KeyEventResult.handled;
    }

    // 3. Instant Local Buffer Scrolling: Shift + PageUp / Shift + PageDown / Shift + Home / Shift + End
    if (isShift && !isCtrl && !isAlt) {
      if (key == LogicalKeyboardKey.pageUp) {
        _scrollByPages(tab, -0.85);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.pageDown) {
        _scrollByPages(tab, 0.85);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.home) {
        _scrollToTop(tab);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.end) {
        _scrollToBottom(tab);
        return KeyEventResult.handled;
      }
    }

    return _encodeModifiedChar(tab, event);
  }

  /// Ctrl/Alt with a key whose character depends on the layout (Alt+., Ctrl+/,
  /// Ctrl+], Alt+Shift+1 …): encoded from the character the key types. Letters
  /// and named keys are left to the terminal's key encoder.
  KeyEventResult _encodeModifiedChar(TerminalTab tab, KeyEvent event) {
    final kb = HardwareKeyboard.instance;
    final ctrl = kb.isControlPressed;
    final alt = kb.isAltPressed && !Platform.isMacOS; // Option composes characters on a Mac
    if ((!ctrl && !alt) || kb.isMetaPressed || defaultIsAltGr()) return KeyEventResult.ignored;
    final logical = event.logicalKey;
    // Only character keys: named keys (arrows, Enter, Delete, F-keys, keypad …) have long labels.
    final label = logical.keyLabel;
    if (label.runes.length != 1 || logical == LogicalKeyboardKey.space) return KeyEventResult.ignored;
    if (logical.keyId >= LogicalKeyboardKey.keyA.keyId && logical.keyId <= LogicalKeyboardKey.keyZ.keyId) {
      return KeyEventResult.ignored;
    }
    final ch = (event.character != null && event.character!.runes.length == 1) ? event.character! : label;
    final handled = tab.terminal.charInput(ch.runes.first, ctrl: ctrl, alt: alt);
    return handled ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  /// "Export window": snapshot of what this tab renders next to the exact bytes it
  /// received, saved to files and shown with copy buttons, for debugging rendering
  /// (wrapping, size mismatches, stale tmux paint).
  Future<void> _exportWindow(TerminalTab tab) async {
    ShellInfo? info;
    String daemonBuild = 'unknown';
    try {
      for (final s in await widget.client.listShells()) {
        if (s.id == tab.shellId) info = s;
      }
      final st = await widget.client.getStatus();
      daemonBuild = st.build.isEmpty ? 'v${st.version} (older than build reporting)' : 'v${st.build}';
    } catch (_) {}
    final fixed = tab.customCols != null && tab.customRows != null;
    final export = TerminalExport.capture(
      terminal: tab.terminal,
      source: tab.session.rawSource,
      sourceTruncated: tab.session.rawSourceTruncated,
      info: {
        'shell': '#${tab.shellId} (${tab.host})',
        'app version': 'v${UpdateService.fullVersion}',
        'daemon version': daemonBuild,
        'pty size (daemon)': info == null ? 'unknown' : '${info.cols} x ${info.rows}',
        'attached clients': info?.attachedClients ?? 'unknown',
        'tmux take over': tab.tmuxTakeOver,
        'tmux peer (other terminal)': info == null
            ? 'unknown'
            : (info.hasTmuxPeer ? '${info.tmuxPeerCols} x ${info.tmuxPeerRows}' : 'none'),
        'sizing': tab.followShellSize
            ? (tab.followTmuxPeer ? 'following the other tmux client' : 'following another terminal')
            : (fixed ? 'custom grid' : 'auto-fit to window'),
        'font size': fixed ? (_fitValue?.fontSize.toStringAsFixed(2) ?? '?') : _baseFontSize,
        'zoom': _scaleOf(tab.transformController.value).toStringAsFixed(2),
        'tmux detected': tab.session.isTmuxDetected,
      },
    );

    String savedNote;
    try {
      final stamp = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
      final paths = await export.writeTo(TerminalExport.defaultDir(), 'shell${tab.shellId}-$stamp');
      savedNote = 'Saved:\n${paths.join('\n')}';
    } catch (e) {
      savedNote = 'Could not save files: $e';
    }
    if (!mounted) return;

    Widget section(String title, String body, String copyText) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: TermaxalColors.signature)),
              const Spacer(),
              TextButton.icon(
                icon: const Icon(Icons.copy, size: 14),
                label: const Text('Copy', style: TextStyle(fontSize: 12)),
                onPressed: () => _copyToClipboard(copyText),
              ),
            ],
          ),
          Container(
            height: 220,
            width: double.infinity,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: TermaxalColors.canvas,
              border: Border.all(color: Colors.white12),
              borderRadius: BorderRadius.circular(4),
            ),
            child: SingleChildScrollView(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(
                  body,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white, height: 1.15),
                ),
              ),
            ),
          ),
        ],
      );
    }

    // The source can be megabytes; preview its tail, copy/save the whole thing.
    const previewChars = 20000;
    final src = export.sourceEscaped;
    final srcPreview = src.length > previewChars ? '… (${src.length - previewChars} earlier chars in the file)\n${src.substring(src.length - previewChars)}' : src;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Row(
          children: [
            Icon(Icons.bug_report_outlined, color: TermaxalColors.signature, size: 20),
            SizedBox(width: 8),
            Text('Export Window'),
          ],
        ),
        content: SizedBox(
          width: 760,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(export.header, style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70)),
                const SizedBox(height: 10),
                section('Current window (${tab.terminal.viewWidth} × ${tab.terminal.viewHeight})', export.screen, export.screenFile),
                const SizedBox(height: 10),
                section('Terminal source (raw stream, escaped)', srcPreview, export.sourceFile),
                const SizedBox(height: 10),
                SelectableText(savedNote, style: const TextStyle(fontSize: 11, color: Colors.white54)),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _copyToClipboard('${export.screenFile}\n# ===== source =====\n${export.sourceEscaped}\n'),
            child: const Text('Copy Both'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.save_alt, size: 16),
            label: const Text('Save to file…'),
            style: FilledButton.styleFrom(backgroundColor: TermaxalColors.signature, foregroundColor: Colors.black87),
            onPressed: () => saveReportToFile(
              ctx,
              reportFileName('window-shell${tab.shellId}'),
              '${export.screenFile}\n# ===== source =====\n${export.sourceEscaped}\n',
            ),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _copyToClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(milliseconds: 1200),
        backgroundColor: TermaxalColors.snackbar,
        content: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.check_circle_outline, color: Colors.cyanAccent, size: 16),
            const SizedBox(width: 8),
            Text(
              'Copied ${text.length} chars to clipboard',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pasteFromClipboard(TerminalTab tab) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    await _pasteText(tab, data?.text);
  }

  /// Pastes [text], asking first when it has several lines and the app doesn't
  /// take bracketed paste (a shell would run every line as it arrives).
  Future<void> _pasteText(TerminalTab tab, String? text) async {
    if (text == null || text.isEmpty) return;
    final lines = text.replaceAll('\r\n', '\n').split(RegExp(r'[\r\n]'));
    if (lines.length > 1 && !tab.terminal.bracketedPasteMode && TerminalPreferencesService.confirmMultilinePaste) {
      final ok = await _confirmMultilinePaste(lines);
      if (ok != true || !mounted) return;
    }

    tab.session.terminal.paste(text);
    tab.terminalController.clearSelection();

    if (tab.scrollController.hasClients) {
      tab.scrollController.jumpTo(tab.scrollController.position.maxScrollExtent);
    }
  }

  Future<bool?> _confirmMultilinePaste(List<String> lines) {
    var dontAsk = false;
    final preview = lines.take(12).join('\n') + (lines.length > 12 ? '\n…' : '');
    return showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text('Paste ${lines.length} lines?'),
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Each line break may run a command right away.', style: TextStyle(fontSize: 14)),
                const SizedBox(height: 10),
                Container(
                  constraints: const BoxConstraints(maxHeight: 240),
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  color: TermaxalColors.canvas,
                  child: SingleChildScrollView(
                    child: Text(preview, style: const TextStyle(fontFamily: 'monospace', fontSize: 14, color: Colors.white70)),
                  ),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: dontAsk,
                  onChanged: (v) => setD(() => dontAsk = v ?? false),
                  title: const Text("Don't ask again", style: TextStyle(fontSize: 14)),
                  controlAffinity: ListTileControlAffinity.leading,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                if (dontAsk) TerminalPreferencesService.setConfirmMultilinePaste(false);
                Navigator.pop(ctx, true);
              },
              child: const Text('Paste'),
            ),
          ],
        ),
      ),
    );
  }

  /// Opens a link from the terminal in the system's browser / mail app. Only web
  /// and mail links, plus file links on a local shell (a remote one names files
  /// on another machine).
  Future<void> _openLink(TerminalTab tab, TerminalLink link) async {
    final uri = Uri.tryParse(link.uri);
    final scheme = uri?.scheme.toLowerCase() ?? '';
    final local = tab.host == 'local' || tab.host == 'localhost' || tab.host == '127.0.0.1';
    final allowed = {'http', 'https', 'mailto', 'ftp'}.contains(scheme) || (scheme == 'file' && local);
    var opened = false;
    if (uri != null && allowed) {
      try {
        opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {}
    }
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(allowed ? 'Could not open ${link.uri}' : 'Not opened (${scheme.isEmpty ? 'unknown' : scheme} link): ${link.uri}'),
        action: SnackBarAction(label: 'Copy', onPressed: () => _copyToClipboard(link.uri)),
      ));
    }
  }

  void _showLinkMenu(TerminalTab tab, TerminalLink link, Offset at) {
    showMenu<void>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx + 1, at.dy + 1),
      color: const Color(0xFF182030),
      items: [
        PopupMenuItem(
          enabled: false,
          child: Text(link.uri, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: Colors.white54)),
        ),
        PopupMenuItem(onTap: () => _openLink(tab, link), child: const Text('Open Link')),
        PopupMenuItem(onTap: () => _copyToClipboard(link.uri), child: const Text('Copy Link Address')),
      ],
    );
  }

  /// OSC 52 from a program in the terminal (tmux, vim, an `osc52` helper on a
  /// remote host): copying to the clipboard is allowed; reading it is asked about
  /// (or as set), since anything printed into the terminal can request it.
  Future<void> _onClipboardEscape(TerminalTab tab, List<String> args) async {
    final req = Osc52.parse(args);
    if (req == null || !mounted) return;
    if (!req.read) {
      await Clipboard.setData(ClipboardData(text: req.text!));
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(milliseconds: 1500),
        content: Text('${tab.title} copied ${req.text!.length} chars to the clipboard'),
      ));
      return;
    }
    var policy = TerminalPreferencesService.clipboardRead;
    if (policy == ClipboardReadPolicy.ask) {
      final answer = await showDialog<ClipboardReadPolicy?>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Allow reading the clipboard?'),
          content: Text('A program in ${tab.title} asks for the contents of your clipboard.',
              style: const TextStyle(fontSize: 14)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, ClipboardReadPolicy.deny), child: const Text('Never')),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Deny')),
            TextButton(onPressed: () => Navigator.pop(ctx, ClipboardReadPolicy.allow), child: const Text('Always Allow')),
            FilledButton(onPressed: () => Navigator.pop(ctx, ClipboardReadPolicy.ask), child: const Text('Allow Once')),
          ],
        ),
      );
      if (answer == null) return;
      if (answer != ClipboardReadPolicy.ask) await TerminalPreferencesService.setClipboardRead(answer);
      policy = answer == ClipboardReadPolicy.ask ? ClipboardReadPolicy.allow : answer;
    }
    if (policy != ClipboardReadPolicy.allow) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    tab.session.sendInput(Osc52.reply(data?.text ?? ''));
  }

  void _scrollByPages(TerminalTab tab, double factor) {
    if (!tab.scrollController.hasClients) return;
    final pos = tab.scrollController.position;
    final target = (tab.scrollController.offset + pos.viewportDimension * factor).clamp(0.0, pos.maxScrollExtent);
    tab.scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
    );
  }

  void _scrollToTop(TerminalTab tab) {
    if (!tab.scrollController.hasClients) return;
    tab.scrollController.animateTo(
      0.0,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  void _scrollToBottom(TerminalTab tab) {
    if (!tab.scrollController.hasClients) return;
    tab.scrollController.animateTo(
      tab.scrollController.position.maxScrollExtent,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  void _showTerminalContextMenu(Offset globalPosition, TerminalTab tab, [CellOffset? cell]) {
    final link = cell == null ? null : linkAt(tab.terminal, cell, hyperlinks: tab.hyperlinks);
    final hasSelection = tab.terminalController.selection != null;
    final selectionText = hasSelection ? _getFormattedSelectionText(tab.terminal, tab.terminalController.selection!) : '';

    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx + 1,
        globalPosition.dy + 1,
      ),
      color: const Color(0xFF182030),
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: Color(0xFF2C394F)),
      ),
      items: <PopupMenuEntry<void>>[
        if (link != null) ...[
          PopupMenuItem<void>(
            onTap: () => _openLink(tab, link),
            child: const Row(
              children: [
                Icon(Icons.open_in_new, size: 16, color: TermaxalColors.signature),
                SizedBox(width: 10),
                Text('Open Link', style: TextStyle(color: Colors.white, fontSize: 13)),
              ],
            ),
          ),
          PopupMenuItem<void>(
            onTap: () => _copyToClipboard(link.uri),
            child: const Row(
              children: [
                Icon(Icons.link, size: 16, color: TermaxalColors.signature),
                SizedBox(width: 10),
                Text('Copy Link Address', style: TextStyle(color: Colors.white, fontSize: 13)),
              ],
            ),
          ),
          const PopupMenuDivider(height: 8),
        ],
        PopupMenuItem<void>(
          enabled: hasSelection && selectionText.isNotEmpty,
          onTap: () {
            if (selectionText.isNotEmpty) {
              _copyToClipboard(selectionText);
              tab.terminalController.clearSelection();
            }
          },
          child: Row(
            children: [
              Icon(Icons.copy, size: 16, color: hasSelection ? Colors.cyanAccent : Colors.white24),
              const SizedBox(width: 10),
              Text('Copy', style: TextStyle(color: hasSelection ? Colors.white : Colors.white38, fontSize: 13)),
              const Spacer(),
              const Text('Ctrl+C', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        PopupMenuItem(
          onTap: () => _pasteFromClipboard(tab),
          child: const Row(
            children: [
              Icon(Icons.paste, size: 16, color: Colors.greenAccent),
              SizedBox(width: 10),
              Text('Paste', style: TextStyle(color: Colors.white, fontSize: 13)),
              Spacer(),
              Text('Ctrl+V', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        const PopupMenuDivider(height: 8),
        PopupMenuItem(
          onTap: () => _selectAll(tab),
          child: Row(
            children: [
              const Icon(Icons.select_all, size: 16, color: Colors.white70),
              const SizedBox(width: 10),
              const Text('Select All', style: TextStyle(color: Colors.white, fontSize: 13)),
              const Spacer(),
              Text(Platform.isMacOS ? 'Cmd+A' : 'Ctrl+Shift+A', style: const TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        if (hasSelection)
          PopupMenuItem(
            onTap: () => tab.terminalController.clearSelection(),
            child: const Row(
              children: [
                Icon(Icons.clear, size: 16, color: Colors.white70),
                SizedBox(width: 10),
                Text('Clear Selection', style: TextStyle(color: Colors.white, fontSize: 13)),
              ],
            ),
          ),
        PopupMenuItem(
          onTap: () => setState(() => tab.findOpen = true),
          child: Row(
            children: [
              const Icon(Icons.search, size: 16, color: Colors.white70),
              const SizedBox(width: 10),
              const Text('Find…', style: TextStyle(color: Colors.white, fontSize: 13)),
              const Spacer(),
              Text(Platform.isMacOS ? 'Cmd+F' : 'Ctrl+Shift+F', style: const TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        const PopupMenuDivider(height: 8),
        CheckedPopupMenuItem<void>(
          checked: TerminalPreferencesService.copyOnSelect,
          onTap: () => TerminalPreferencesService.setCopyOnSelect(!TerminalPreferencesService.copyOnSelect),
          child: const Text('Copy on Select', style: TextStyle(color: Colors.white, fontSize: 13)),
        ),
        CheckedPopupMenuItem<void>(
          checked: TerminalPreferencesService.confirmMultilinePaste,
          onTap: () => TerminalPreferencesService.setConfirmMultilinePaste(!TerminalPreferencesService.confirmMultilinePaste),
          child: const Text('Confirm Multi-line Paste', style: TextStyle(color: Colors.white, fontSize: 13)),
        ),
        PopupMenuItem<void>(
          onTap: () {
            const next = {
              ClipboardReadPolicy.ask: ClipboardReadPolicy.allow,
              ClipboardReadPolicy.allow: ClipboardReadPolicy.deny,
              ClipboardReadPolicy.deny: ClipboardReadPolicy.ask,
            };
            TerminalPreferencesService.setClipboardRead(next[TerminalPreferencesService.clipboardRead]!);
          },
          child: Row(
            children: [
              const Icon(Icons.content_paste_search, size: 16, color: Colors.white70),
              const SizedBox(width: 10),
              Text(
                'Programs Reading Clipboard: ${switch (TerminalPreferencesService.clipboardRead) {
                  ClipboardReadPolicy.ask => 'Ask',
                  ClipboardReadPolicy.allow => 'Allow',
                  ClipboardReadPolicy.deny => 'Never',
                }}',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ),
        ),
        const PopupMenuDivider(height: 8),
        if (tab.tmuxPeerPresent || tab.tmuxWindowFit != null)
          PopupMenuItem(
            onTap: () => _setTmuxTakeOver(tab, !tab.tmuxTakeOver),
            child: Row(
              children: [
                Icon(tab.tmuxTakeOver ? Icons.fit_screen : Icons.open_in_full, size: 16, color: TermaxalColors.signature),
                const SizedBox(width: 10),
                Text(
                  tab.tmuxTakeOver ? 'tmux: Keep Other Terminal\'s Size' : 'tmux: Take Over (Use This Window\'s Size)',
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ],
            ),
          ),
        PopupMenuItem(
          onTap: () => _exportWindow(tab),
          child: const Row(
            children: [
              Icon(Icons.bug_report_outlined, size: 16, color: TermaxalColors.signature),
              SizedBox(width: 10),
              Text('Export Window (debug)', style: TextStyle(color: Colors.white, fontSize: 13)),
            ],
          ),
        ),
        PopupMenuItem(
          onTap: () => tab.session.sendInput('\x0c'),
          child: const Row(
            children: [
              Icon(Icons.refresh, size: 16, color: TermaxalColors.signature),
              SizedBox(width: 10),
              Text('Redraw Screen', style: TextStyle(color: Colors.white, fontSize: 13)),
              Spacer(),
              Text('Ctrl+L', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        PopupMenuItem(
          onTap: () => _scrollToTop(tab),
          child: const Row(
            children: [
              Icon(Icons.vertical_align_top, size: 16, color: Colors.white70),
              SizedBox(width: 10),
              Text('Scroll to Top', style: TextStyle(color: Colors.white, fontSize: 13)),
              Spacer(),
              Text('Shift+Home', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        PopupMenuItem(
          onTap: () => _scrollToBottom(tab),
          child: const Row(
            children: [
              Icon(Icons.vertical_align_bottom, size: 16, color: Colors.white70),
              SizedBox(width: 10),
              Text('Scroll to Bottom', style: TextStyle(color: Colors.white, fontSize: 13)),
              Spacer(),
              Text('Shift+End', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
        const PopupMenuDivider(height: 8),
        PopupMenuItem(
          onTap: () => tab.session.sendInput('\x03'),
          child: const Row(
            children: [
              Icon(Icons.cancel_outlined, size: 16, color: Colors.amberAccent),
              SizedBox(width: 10),
              Text('Send Interrupt (SIGINT)', style: TextStyle(color: Colors.amberAccent, fontSize: 13)),
              Spacer(),
              Text('^C', style: TextStyle(color: Colors.white38, fontSize: 11)),
            ],
          ),
        ),
      ],
    );
  }

  void _showHandoffDialog() {
    final activeTab = _activeTab;
    HandoffDialog.show(
      context,
      client: widget.client,
      currentHost: activeTab?.host,
      currentCwd: activeTab?.cwd,
      currentShellId: activeTab?.shellId,
      onResumeSession: (host, shellId, command) async {
        if (shellId != null) {
          _attachTab(shellId, host);
        } else {
          try {
            final res = await widget.client.openShell(
              host: host,
              command: command,
              cols: _defaultCols,
              rows: _defaultRows,
            );
            final newId = res['shell_id'] as int? ?? 0;
            _attachTab(newId, host);
          } catch (e) {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Failed to resume handoff: ${e is RpcException ? e.message : e}')),
            );
          }
        }
      },
    );
  }

  void _showNewSessionDialog() {
    final hostCtrl = TextEditingController();
    final cmdCtrl = TextEditingController();
    bool isLocal = false;
    bool isTmux = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          backgroundColor: TermaxalColors.dialog,
          title: const Text('Open Interactive Terminal'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Mode selector
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(
                      value: false,
                      icon: Icon(Icons.cloud_outlined, size: 16),
                      label: Text('Remote SSH'),
                    ),
                    ButtonSegment(
                      value: true,
                      icon: Icon(Icons.laptop, size: 16),
                      label: Text('Local Shell'),
                    ),
                  ],
                  selected: {isLocal},
                  onSelectionChanged: (set) => setDialogState(() => isLocal = set.first),
                ),
                const SizedBox(height: 16),
                if (!isLocal) ...[
                  TextField(
                    controller: hostCtrl,
                    decoration: const InputDecoration(
                      labelText: 'SSH Target',
                      hintText: 'e.g. user@server.com or alias',
                    ),
                    autofocus: true,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: cmdCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Optional Remote Command',
                      hintText: 'defaults to login shell',
                    ),
                  ),
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Wrap in Tmux session (auto-resume)', style: TextStyle(fontSize: 12)),
                    value: isTmux,
                    onChanged: (val) => setDialogState(() => isTmux = val ?? false),
                  ),
                ] else ...[
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.cyanAccent.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.3)),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.info_outline, size: 16, color: Colors.cyanAccent),
                        SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Spawns a local PTY workstation session (\$SHELL / bash). Zero latency, full hardware terminal emulation.',
                            style: TextStyle(fontSize: 11, color: Colors.white70),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: cmdCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Custom Shell Command (Optional)',
                      hintText: 'defaults to \$SHELL (e.g. zsh, fish, wsl)',
                    ),
                    autofocus: true,
                  ),
                ],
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
                final targetHost = isLocal ? 'local' : hostCtrl.text.trim();
                if (targetHost.isEmpty) return;
                var cmd = cmdCtrl.text.trim();
                if (!isLocal && isTmux && cmd.isEmpty) {
                  cmd = 'tmux new-session -A -s main';
                }
                Navigator.pop(ctx);

                try {
                  final res = isLocal
                      ? await widget.client.openLocalShell(
                          command: cmd.isEmpty ? null : cmd,
                          cols: _defaultCols,
                          rows: _defaultRows,
                        )
                      : await widget.client.openShell(
                          host: targetHost,
                          command: cmd.isEmpty ? null : cmd,
                          cols: _defaultCols,
                          rows: _defaultRows,
                        );
                  final shellId = res['shell_id'] as int? ?? 0;
                  _attachTab(shellId, targetHost);
                } catch (e) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Failed to open shell: $e')),
                  );
                }
              },
              child: Text(isLocal ? 'Launch Local Shell' : 'Connect'),
            ),
          ],
        ),
      ),
    );
  }

  bool _isRemoteHost(String host) {
    final h = host.trim().toLowerCase();
    return h.isNotEmpty && h != 'local';
  }

  void _syncActiveMobileTerminal(bool isCompact) {
    final shouldBeActive = isCompact && _activeTab != null && !_mobileNavExited;
    if (shouldBeActive == _lastReportedActiveMobile) return;
    _lastReportedActiveMobile = shouldBeActive;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onActiveTerminalChanged?.call(_lastReportedActiveMobile);
    });
  }

  void _setActiveMobileTerminalNow(bool active) {
    if (_lastReportedActiveMobile == active) return;
    _lastReportedActiveMobile = active;
    widget.onActiveTerminalChanged?.call(active);
  }

  void _handleMobileBack() {
    _setActiveMobileTerminalNow(false);
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      _activeTab?.focusNode.unfocus();
      setState(() => _mobileNavExited = true);
    }
  }

  void _openHostSftp(String host) {
    if (widget.onOpenHostSftp != null) {
      _setActiveMobileTerminalNow(false);
      widget.onOpenHostSftp!(host);
    } else {
      setState(() => _drawerOpen = !_drawerOpen);
    }
  }

  void _openHostTunnels(String host) {
    if (widget.onOpenHostTunnels != null) {
      _setActiveMobileTerminalNow(false);
      widget.onOpenHostTunnels!(host);
    }
  }

  Future<void> _toggleVirtualBar() async {
    final messenger = ScaffoldMessenger.of(context);
    final newVisible = await TerminalPreferencesService.toggleVirtualBar();
    setState(() {
      _virtualBarVisible = newVisible;
    });
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 3),
        content: Text(
          newVisible
              ? 'On-screen modifier keys shown (Ctrl/Alt/Esc/Arrows)'
              : 'On-screen modifier keys hidden (Physical keyboard mode)',
        ),
        action: SnackBarAction(
          label: 'Reset Auto',
          textColor: _signatureColor,
          onPressed: () async {
            await TerminalPreferencesService.setKeyboardMode(VirtualKeyboardMode.autoDetect);
            setState(() {
              _virtualBarVisible = TerminalPreferencesService.isVirtualBarVisible();
            });
          },
        ),
      ),
    );
  }

  Widget _buildHeaderQuickPill({
    required IconData icon,
    required String label,
    required String tooltip,
    required VoidCallback onTap,
    required double fontSize,
  }) {
    return Tooltip(
      message: tooltip,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: InkWell(
          onTap: () {
            HapticFeedback.lightImpact();
            onTap();
          },
          borderRadius: BorderRadius.circular(14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: _signatureColor.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: _signatureColor.withValues(alpha: 0.45)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: _signatureColor),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeTab = _activeTab;
    final isCompact = MediaQuery.sizeOf(context).width < TermaxalBreakpoints.compact;
    final canPop = Navigator.of(context).canPop();
    _syncActiveMobileTerminal(isCompact);
    final hasRemoteHost = activeTab != null && _isRemoteHost(activeTab.host);
    final fs = minFont(context);
    final showQuickBar = _virtualBarVisible ||
        (isCompact && TerminalPreferencesService.keyboardMode == VirtualKeyboardMode.autoDetect);

    return PopScope(
      canPop: canPop || !(_lastReportedActiveMobile && isCompact),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _setActiveMobileTerminalNow(false);
        } else if (isCompact && _activeTab != null) {
          _activeTab?.focusNode.unfocus();
          _setActiveMobileTerminalNow(false);
          setState(() => _mobileNavExited = true);
        }
      },
      child: Scaffold(
      backgroundColor: TermaxalColors.canvas,
      appBar: AppBar(
        leading: (canPop || (isCompact && activeTab != null && !_mobileNavExited))
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back',
                onPressed: _handleMobileBack,
              )
            : null,
        title: isCompact
            ? Text(
                activeTab?.title ?? 'Terminal',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: fs + 2, fontWeight: FontWeight.w600),
              )
            : const Text('Termaxal Terminal Workstation'),
        backgroundColor: TermaxalColors.surfaceBar,
        elevation: 0,
        actions: [
          if (hasRemoteHost) ...[
            _buildHeaderQuickPill(
              icon: Icons.folder_shared_outlined,
              label: 'SFTP',
              tooltip: 'Open SFTP for ${activeTab.host}',
              onTap: () => _openHostSftp(activeTab.host),
              fontSize: fs,
            ),
            if (widget.onOpenHostTunnels != null)
              _buildHeaderQuickPill(
                icon: Icons.alt_route,
                label: 'Tunnels',
                tooltip: 'Open Tunnels for ${activeTab.host}',
                onTap: () => _openHostTunnels(activeTab.host),
                fontSize: fs,
              ),
          ],
          if (!isCompact) ...[
          // Live Background Ping & Predictive Input Status
          ValueListenableBuilder<int?>(
            valueListenable: ConnectivityService.instance.latencyMsNotifier,
            builder: (ctx, latency, _) {
              final quality = ConnectivityService.instance.currentQuality;
              final isHigh = (latency ?? 0) >= 80;
              return Tooltip(
                message: latency != null
                    ? 'Background Ping: ${latency}ms (${quality.name})\nPredictive Text: ${isHigh ? "ENGAGED (0-lag editing)" : "Standby"}\nTap for settings'
                    : 'Background Ping (Idle)',
                child: InkWell(
                  onTap: _showLatencyAndPredictiveDialog,
                  borderRadius: BorderRadius.circular(12),
                  child: LatencyStatusPill(
                    latencyMs: latency,
                    quality: quality,
                    fontSize: fs,
                    idleLabel: 'Ping',
                    showPredictiveBolt: true,
                    margin: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    borderRadius: 12,
                  ),
                ),
              );
            },
          ),
          // Virtual modifier keys toggle button (Auto-detected / manual toggle)
          IconButton(
            icon: Icon(
              _virtualBarVisible ? Icons.keyboard_alt : Icons.keyboard_alt_outlined,
              color: _virtualBarVisible ? _signatureColor : Colors.white70,
            ),
            tooltip: _virtualBarVisible
                ? 'On-Screen Keys (Ctrl/Alt/Esc) are Shown (Click to Hide)'
                : 'On-Screen Keys (Ctrl/Alt/Esc) are Hidden (Click to Show)',
            onPressed: _toggleVirtualBar,
          ),
          // Code Snippets Palette
          IconButton(
            icon: Icon(Icons.code, color: Colors.purpleAccent.shade100),
            tooltip: 'Parameterized Snippets Palette',
            onPressed: () => SnippetPaletteModal.show(context, _executeCommand),
          ),
          // Device Handoff & Session Transfer
          IconButton(
            icon: const Icon(
              Icons.phonelink_ring_outlined,
              color: Colors.cyanAccent,
            ),
            tooltip: 'Device Handoff & Session Transfer',
            onPressed: _showHandoffDialog,
          ),
          // Tmux quick toggle
          IconButton(
            icon: Icon(
              _tmuxToolbarOpen ? Icons.dashboard_customize : Icons.dashboard_customize_outlined,
              color: _tmuxToolbarOpen ? Colors.greenAccent : Colors.white70,
            ),
            tooltip: 'Toggle Tmux Control Bar',
            onPressed: () => setState(() => _tmuxToolbarOpen = !_tmuxToolbarOpen),
          ),
          // Virtual dimensions & scaling
          IconButton(
            icon: Icon(
              Icons.aspect_ratio,
              color: activeTab?.customCols != null ? Colors.cyanAccent : Colors.white70,
            ),
            tooltip: 'Virtual Terminal Dimensions & Grid',
            onPressed: _showDimensionSettingsDialog,
          ),
          // Debug snapshot: rendered window + raw terminal source
          IconButton(
            icon: const Icon(Icons.bug_report_outlined, color: Colors.white70),
            tooltip: 'Export Window (rendered text + raw source)',
            onPressed: activeTab == null ? null : () => _exportWindow(activeTab),
          ),
          // SFTP drawer toggle
          IconButton(
            icon: Icon(
              _drawerOpen ? Icons.folder_open : Icons.folder_outlined,
              color: _drawerOpen ? Colors.cyanAccent : Colors.white70,
            ),
            tooltip: 'Files (SFTP drawer)',
            onPressed: () {
              setState(() {
                _drawerOpen = !_drawerOpen;
              });
            },
          ),
          // Active Session Management Menu (Disconnect vs Terminate)
          if (activeTab != null)
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert, color: Colors.white70),
              tooltip: 'Session Controls (#${activeTab.shellId} ${activeTab.host})',
              color: TermaxalColors.dialog,
              onSelected: (val) async {
                final idx = _activeTabIndex;
                if (val == 'disconnect') {
                  _disconnectTab(idx);
                } else if (val == 'terminate') {
                  _confirmTerminateTab(idx);
                } else if (val == 'rename') {
                  _renameTab(idx);
                }
              },
              itemBuilder: (ctx) => [
                PopupMenuItem(
                  enabled: false,
                  child: Text(
                    'Session #${activeTab.shellId} • ${activeTab.host}',
                    style: TextStyle(fontWeight: FontWeight.bold, color: _signatureColor, fontSize: fs),
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'disconnect',
                  child: Row(
                    children: [
                      const Icon(Icons.link_off, size: 16, color: Colors.amberAccent),
                      const SizedBox(width: 8),
                      Text('Disconnect Tab (Keep Running)', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'terminate',
                  child: Row(
                    children: [
                      const Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
                      const SizedBox(width: 8),
                      Text('Terminate Process (Kill)', style: TextStyle(fontSize: fs, color: Colors.redAccent)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'rename',
                  child: Row(
                    children: [
                      const Icon(Icons.edit, size: 16, color: Colors.white70),
                      const SizedBox(width: 8),
                      Text('Rename Tab', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
              ],
            ),
          const SizedBox(width: 8),
          FilledButton.icon(
            icon: const Icon(Icons.add, size: 18),
            label: const Text('New Session'),
            onPressed: _showNewSessionDialog,
          ),
          const SizedBox(width: 16),
          ] else ...[
            // Compact mobile overflow menu
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert, color: Colors.white70),
              tooltip: 'Terminal Actions',
              color: TermaxalColors.dialog,
              onSelected: (val) {
                final idx = _activeTabIndex;
                switch (val) {
                  case 'new_session':
                    _showNewSessionDialog();
                  case 'latency':
                    _showLatencyAndPredictiveDialog();
                  case 'keys':
                    _toggleVirtualBar();
                  case 'snippets':
                    SnippetPaletteModal.show(context, _executeCommand);
                  case 'handoff':
                    _showHandoffDialog();
                  case 'tmux':
                    setState(() => _tmuxToolbarOpen = !_tmuxToolbarOpen);
                  case 'dimensions':
                    _showDimensionSettingsDialog();
                  case 'drawer':
                    setState(() => _drawerOpen = !_drawerOpen);
                  case 'export':
                    if (activeTab != null) _exportWindow(activeTab);
                  case 'rename':
                    if (activeTab != null) _renameTab(idx);
                  case 'disconnect':
                    if (activeTab != null) _disconnectTab(idx);
                  case 'terminate':
                    if (activeTab != null) _confirmTerminateTab(idx);
                }
              },
              itemBuilder: (ctx) => [
                PopupMenuItem(
                  value: 'new_session',
                  child: Row(
                    children: [
                      const Icon(Icons.add, size: 16, color: _signatureColor),
                      const SizedBox(width: 8),
                      Text('New Session', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'keys',
                  child: Row(
                    children: [
                      const Icon(Icons.keyboard_alt_outlined, size: 16, color: _signatureColor),
                      const SizedBox(width: 8),
                      Text(showQuickBar ? 'Hide Quick Keys' : 'Show Quick Keys', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'snippets',
                  child: Row(
                    children: [
                      Icon(Icons.code, size: 16, color: Colors.purpleAccent.shade100),
                      const SizedBox(width: 8),
                      Text('Snippets', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'tmux',
                  child: Row(
                    children: [
                      Icon(Icons.dashboard_customize_outlined, size: 16, color: _tmuxToolbarOpen ? Colors.greenAccent : Colors.white70),
                      const SizedBox(width: 8),
                      Text('Tmux Bar', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'latency',
                  child: Row(
                    children: [
                      const Icon(Icons.network_check, size: 16, color: _signatureColor),
                      const SizedBox(width: 8),
                      Text('Latency & Echo', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'dimensions',
                  child: Row(
                    children: [
                      const Icon(Icons.aspect_ratio, size: 16, color: Colors.white70),
                      const SizedBox(width: 8),
                      Text('Grid Dimensions', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'handoff',
                  child: Row(
                    children: [
                      const Icon(Icons.phonelink_ring_outlined, size: 16, color: Colors.cyanAccent),
                      const SizedBox(width: 8),
                      Text('Device Handoff', style: TextStyle(fontSize: fs)),
                    ],
                  ),
                ),
                if (activeTab != null) ...[
                  PopupMenuItem(
                    value: 'drawer',
                    child: Row(
                      children: [
                        Icon(_drawerOpen ? Icons.folder_open : Icons.folder_outlined, size: 16, color: Colors.white70),
                        const SizedBox(width: 8),
                        Text(_drawerOpen ? 'Hide SFTP Drawer' : 'SFTP Drawer', style: TextStyle(fontSize: fs)),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'export',
                    child: Row(
                      children: [
                        const Icon(Icons.bug_report_outlined, size: 16, color: Colors.white70),
                        const SizedBox(width: 8),
                        Text('Export Window', style: TextStyle(fontSize: fs)),
                      ],
                    ),
                  ),
                  const PopupMenuDivider(),
                  PopupMenuItem(
                    value: 'rename',
                    child: Row(
                      children: [
                        const Icon(Icons.edit, size: 16, color: Colors.white70),
                        const SizedBox(width: 8),
                        Text('Rename Tab', style: TextStyle(fontSize: fs)),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'disconnect',
                    child: Row(
                      children: [
                        const Icon(Icons.link_off, size: 16, color: Colors.amberAccent),
                        const SizedBox(width: 8),
                        Text('Disconnect Tab', style: TextStyle(fontSize: fs)),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'terminate',
                    child: Row(
                      children: [
                        const Icon(Icons.stop_circle_outlined, size: 16, color: Colors.redAccent),
                        const SizedBox(width: 8),
                        Text('Terminate Process', style: TextStyle(fontSize: fs, color: Colors.redAccent)),
                      ],
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(width: 4),
          ],
        ],
        bottom: _tabs.isEmpty
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(40),
                child: Container(
                  color: const Color(0xFF10141D),
                  height: 40,
                  child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    itemCount: _tabs.length,
                    itemBuilder: (ctx, i) {
                      final t = _tabs[i];
                      final isSelected = i == _activeTabIndex;
                      return InkWell(
                        onTap: () {
                          setState(() {
                            _activeTabIndex = i;
                            _mobileNavExited = false;
                          });
                          ConnectivityService.instance.setActiveHost(t.host);
                        },
                        onDoubleTap: () => _renameTab(i),
                        onSecondaryTap: () => _showTabMenu(i),
                        onLongPress: () => _showTabMenu(i),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          decoration: BoxDecoration(
                            color: isSelected ? TermaxalColors.canvas : Colors.transparent,
                            border: Border(
                              bottom: BorderSide(
                                color: isSelected ? Colors.cyanAccent : Colors.transparent,
                                width: 2,
                              ),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.terminal, size: 16, color: Colors.cyanAccent),
                              const SizedBox(width: 8),
                              Text(
                                t.title,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                  color: isSelected ? Colors.white : Colors.white60,
                                ),
                              ),
                              if (isSelected) ...[
                                const SizedBox(width: 6),
                                InkWell(
                                  onTap: () => _renameTab(i),
                                  child: const Icon(Icons.edit, size: 12, color: Colors.white38),
                                ),
                              ],
                              const SizedBox(width: 8),
                              InkWell(
                                onTap: () => _confirmCloseTab(i),
                                child: const Tooltip(
                                  message: 'Disconnect / Close Tab (leaves session running)',
                                  child: Icon(Icons.close, size: 14, color: Colors.white38),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
      ),
      body: activeTab == null
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 580),
                child: Padding(
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.cyanAccent.withValues(alpha: 0.1),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.terminal, size: 52, color: Colors.cyanAccent),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'Terminal Workspace Ready',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.white),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Launch an instant local shell or connect to remote hosts. Sessions persist in the background daemon even when disconnected.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white60, fontSize: 13),
                      ),
                      const SizedBox(height: 24),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        alignment: WrapAlignment.center,
                        children: [
                          FilledButton.icon(
                            icon: const Icon(Icons.computer),
                            label: const Text('Launch Local Shell'),
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.tealAccent.shade700,
                              foregroundColor: Colors.black,
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                            ),
                            onPressed: _launchLocalQuickShell,
                          ),
                          FilledButton.tonalIcon(
                            icon: const Icon(Icons.add),
                            label: const Text('Connect Remote Host'),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                            ),
                            onPressed: _showNewSessionDialog,
                          ),
                        ],
                      ),
                      const SizedBox(height: 32),
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: TermaxalColors.surface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Colors.blueGrey.shade900),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.lightbulb_outline, size: 16, color: Colors.amberAccent),
                                SizedBox(width: 8),
                                Text(
                                  'Pro Tips & Features',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.white),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              '• Double-click or tap the pencil on any tab to rename it.\n'
                              '• Hot-switching: switch between CLI, TUI and GUI without dropping sessions.\n'
                              '• OSC 7 Tracking: SFTP drawer automatically syncs with shell directory changes.\n'
                              '• Virtual Grids: Lock terminal to VT100 80×24 or custom grids without line wrap.',
                              style: TextStyle(fontSize: 12, color: Colors.white70, height: 1.5),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : Column(
              children: [
                // Tmux quick control toolbar
                if (_tmuxToolbarOpen)
                  TmuxToolbar(
                    onSend: (seq) => _activeTab?.session.sendInput(seq),
                    onClose: () => setState(() => _tmuxToolbarOpen = false),
                    onLaunchTmux: _launchTmux,
                  ),

                // Top CWD banner if tracked via OSC 7; also carries the sizing badges,
                // so it is shown whenever one of those applies.
                if (activeTab.cwd != '.' || activeTab.customCols != null || activeTab.tmuxPeerPresent || activeTab.tmuxWindowFit != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    color: const Color(0xFF141A24),
                    child: Row(
                      children: [
                        if (activeTab.cwd != '.') ...[
                          const Icon(Icons.folder_open, size: 14, color: Colors.cyanAccent),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Text(
                            activeTab.cwd != '.' ? 'CWD: ${activeTab.cwd}' : '',
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (activeTab.tmuxPeerPresent || activeTab.tmuxWindowFit != null) ...[
                          Tooltip(
                            message: activeTab.tmuxTakeOver
                                ? 'This view is its own tmux client at this window\'s size; tmux uses the size of the client resized or used last. Click to keep the other terminal\'s size instead.'
                                : 'This tmux session is also open in another terminal; Termaxal keeps that terminal\'s size so it isn\'t disturbed. Click to take over with this window\'s size.',
                            child: InkWell(
                              onTap: () => _setTmuxTakeOver(activeTab, !activeTab.tmuxTakeOver),
                              borderRadius: BorderRadius.circular(4),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  border: Border.all(color: TermaxalColors.signature.withValues(alpha: 0.6)),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  activeTab.tmuxTakeOver ? 'tmux: taken over · keep other size' : 'tmux: shared · take over',
                                  style: const TextStyle(fontSize: 10, color: TermaxalColors.signature),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (activeTab.customCols != null)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: Colors.cyanAccent.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              activeTab.followShellSize
                                  ? '${activeTab.tmuxWindowFit != null ? 'tmux window' : activeTab.followTmuxPeer ? 'tmux size' : 'Shared size'}: ${activeTab.customCols} × ${activeTab.customRows}'
                                  : 'Grid: ${activeTab.customCols} × ${activeTab.customRows}',
                              style: const TextStyle(fontSize: 10, color: Colors.cyanAccent),
                            ),
                          ),
                      ],
                    ),
                  ),

                // Real-time Entity Detection Ribbon
                if (_entityBarOpen && activeTab.tracker.entities.isNotEmpty)
                  EntityBar(
                    entities: activeTab.tracker.entities,
                    activeHost: activeTab.host,
                    client: widget.client,
                    onRevealPathInSftp: _revealPathInDrawer,
                    onInsertToTerminal: (text) => activeTab.session.sendInput(text),
                  ),

                // Terminal view + Zoom overlay + SFTP drawer
                Expanded(
                  child: Row(
                    children: [
                      // Active Terminal View inside InteractiveViewer for Scaling & Panning
                      Expanded(
                        child: Stack(
                          children: [
                            Container(
                              color: TermaxalColors.canvas,
                              child: InteractiveViewer(
                                transformationController: activeTab.transformController,
                                minScale: _minZoom,
                                maxScale: _maxZoom,
                                // The mouse wheel never zooms the viewer by itself (it
                                // scrolls; Ctrl+wheel zooms via TerminalWheel). Pinch
                                // gestures don't use this factor and still zoom.
                                scaleFactor: double.infinity,
                                panEnabled: _isZoomed(activeTab),
                                scaleEnabled: true,
                                panAxis: PanAxis.free,
                                // Always some margin: with none, the viewer snaps any zoom below 100% back.
                                boundaryMargin: const EdgeInsets.all(250),
                                onInteractionEnd: (_) {
                                  setState(() {});
                                },
                                // Wheel scrolls; Ctrl+wheel zooms (see TerminalWheel).
                                child: TerminalWheel(
                                  terminal: activeTab.terminal,
                                  viewKey: activeTab.viewKey,
                                  onZoom: (factor, focal) => _zoomAt(activeTab, factor, focal),
                                  child: Padding(
                                  padding: const EdgeInsets.all(8),
                                  // Fixed grid (followed local terminal or custom dimensions):
                                  // keep the PTY size and scale the font to fit this window.
                                  child: LayoutBuilder(
                                    builder: (context, constraints) {
                                      final fixed = activeTab.customCols != null && activeTab.customRows != null;
                                      final fit = fixed
                                          ? _fitGrid(constraints.biggest, activeTab.customCols!, activeTab.customRows!)
                                          : null;
                                      Widget view = Scrollbar(
                                        controller: activeTab.scrollController,
                                        thumbVisibility: true,
                                        thickness: 7,
                                        radius: const Radius.circular(4),
                                        child: TerminalPointerTools(
                                          key: ValueKey(activeTab),
                                          terminal: activeTab.terminal,
                                          controller: activeTab.terminalController,
                                          scrollController: activeTab.scrollController,
                                          viewKey: activeTab.viewKey,
                                          hyperlinks: activeTab.hyperlinks,
                                          onOpenLink: (link) => _openLink(activeTab, link),
                                          onLinkTap: (link, at) => _showLinkMenu(activeTab, link, at),
                                          onHoverLink: (link) => setState(() => activeTab.hoverLink = link),
                                          onSelectionFinished: () => _onSelectionFinished(activeTab),
                                          onMiddleClick: () async {
                                            final text = activeTab.lastSelection ??
                                                (await Clipboard.getData(Clipboard.kTextPlain))?.text;
                                            await _pasteText(activeTab, text);
                                          },
                                          child: TerminalView(
                                          activeTab.terminal,
                                          key: activeTab.viewKey,
                                          controller: activeTab.terminalController,
                                          scrollController: activeTab.scrollController,
                                          focusNode: activeTab.focusNode,
                                          autofocus: true,
                                          // Copy/paste/select-all are handled above; xterm's defaults
                                          // would swallow Ctrl+A (line start, tmux/screen prefix) and Ctrl+V.
                                          shortcuts: const {},
                                          // iOS sends no key event for Backspace on an empty field.
                                          deleteDetection: Platform.isIOS,
                                          autoResize: !fixed,
                                          textScaler: fixed ? TextScaler.noScaling : null,
                                          theme: TerminalThemes.defaultTheme,
                                          textStyle: _terminalStyle(fit?.fontSize ?? _baseFontSize),
                                          onKeyEvent: (focusNode, event) => _handleTerminalKeyEvent(activeTab, event),
                                          onSecondaryTapDown: (details, offset) =>
                                              _showTerminalContextMenu(details.globalPosition, activeTab, offset),
                                        ),
                                        ),
                                      );
                                      if (fit == null) return view;
                                      // Exactly the grid's pixel size, centred: fills the
                                      // limiting dimension and centres the other one.
                                      view = MediaQuery.removePadding(
                                        context: context,
                                        removeLeft: true,
                                        removeTop: true,
                                        removeRight: true,
                                        removeBottom: true,
                                        child: view,
                                      );
                                      return Center(
                                        child: SizedBox(
                                          width: fit.grid.width,
                                          height: fit.grid.height,
                                          child: view,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                                ),
                              ),
                            ),

                            if (activeTab.findOpen)
                              Positioned(
                                top: 8,
                                right: 16,
                                child: TerminalFindBar(
                                  key: ValueKey(('find', activeTab)),
                                  terminal: activeTab.terminal,
                                  controller: activeTab.terminalController,
                                  scrollController: activeTab.scrollController,
                                  viewKey: activeTab.viewKey,
                                  onClose: () {
                                    setState(() => activeTab.findOpen = false);
                                    activeTab.focusNode.requestFocus();
                                  },
                                ),
                              ),

                            // The link under the mouse and how to open it.
                            if (activeTab.hoverLink != null)
                              Positioned(
                                left: 12,
                                bottom: 12,
                                child: IgnorePointer(
                                  child: Container(
                                    constraints: const BoxConstraints(maxWidth: 560),
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF182030).withValues(alpha: 0.95),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: TermaxalColors.signature.withValues(alpha: 0.5)),
                                    ),
                                    child: Text(
                                      '${activeTab.hoverLink!.uri}  ·  ${Platform.isMacOS ? 'Cmd' : 'Ctrl'}+click to open',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: minFont(context), color: TermaxalColors.signature),
                                    ),
                                  ),
                                ),
                              ),

                            // Floating Jump-to-Bottom badge when scrolled up into past history
                            if (activeTab.isScrolledUp)
                              Positioned(
                                right: 12,
                                bottom: 50,
                                child: Material(
                                  color: Colors.transparent,
                                  elevation: 6,
                                  borderRadius: BorderRadius.circular(20),
                                  child: InkWell(
                                    onTap: () => _scrollToBottom(activeTab),
                                    borderRadius: BorderRadius.circular(20),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF1E2838),
                                        borderRadius: BorderRadius.circular(20),
                                        border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.5)),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.arrow_downward, size: 14, color: Colors.cyanAccent),
                                          SizedBox(width: 4),
                                          Text(
                                            'Jump to Bottom',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                              color: Colors.cyanAccent,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                            // Floating zoom & pan controls in bottom right
                            Positioned(
                              right: 12,
                              bottom: 12,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: const Color(0xFF181F2C).withValues(alpha: 0.85),
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(color: Colors.white12),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      icon: const Icon(Icons.remove, size: 16),
                                      onPressed: () => _zoom(0.85),
                                      tooltip: 'Zoom Out',
                                      visualDensity: VisualDensity.compact,
                                    ),
                                    InkWell(
                                      onTap: _resetZoom,
                                      child: const Padding(
                                        padding: EdgeInsets.symmetric(horizontal: 4),
                                        child: Text('1:1', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.cyanAccent)),
                                      ),
                                    ),
                                    IconButton(
                                      icon: const Icon(Icons.add, size: 16),
                                      onPressed: () => _zoom(1.18),
                                      tooltip: 'Zoom In',
                                      visualDensity: VisualDensity.compact,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),

                      // Split CWD-Synced SFTP Drawer
                      if (_drawerOpen) ...[
                        // Drag the divider to resize the drawer.
                        MouseRegion(
                          cursor: SystemMouseCursors.resizeColumn,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onHorizontalDragUpdate: (d) => setState(() {
                              final max = math.max(280.0, MediaQuery.sizeOf(context).width * 0.7);
                              _drawerWidth = (_drawerWidth - d.delta.dx).clamp(260.0, max);
                            }),
                            child: const SizedBox(
                              width: 6,
                              child: VerticalDivider(width: 6, thickness: 1, color: Color(0xFF2A3344)),
                            ),
                          ),
                        ),
                        SizedBox(
                          width: _drawerWidth,
                          child: _buildSftpDrawer(activeTab),
                        ),
                      ],
                    ],
                  ),
                ),

                // Touch Trackpad Widget (if open)
                if (_trackpadOpen)
                  TrackpadWidget(
                    onKey: _sendKey,
                    onClose: () => setState(() => _trackpadOpen = false),
                  ),

                // Docked Quick Toolbar & Virtual Soft Modifier Bar
                if (showQuickBar)
                  _buildVirtualModifierBar(activeTab, isCompact: isCompact),
              ],
            ),
      ),
    );
  }

  Widget _buildSftpDrawer(TerminalTab tab) {
    return Material(
      color: TermaxalColors.navBar,
      child: FileBrowser(
        key: ValueKey('drawer-${tab.shellId}'),
        client: widget.client,
        host: tab.host,
        path: tab.cwd,
        compact: true,
        onPathChanged: (p) => setState(() => tab.cwd = p),
        onInsertPath: (p) {
          // Single-quoted for the shell.
          tab.session.sendInput(" '${p.replaceAll("'", r"'\''")}' ");
          tab.focusNode.requestFocus();
        },
      ),
    );
  }

  Widget _buildVirtualModifierBar(TerminalTab activeTab, {required bool isCompact}) {
    final fs = minFont(context);
    final hasRemoteHost = _isRemoteHost(activeTab.host);

    return Container(
      decoration: BoxDecoration(
        color: TermaxalColors.surface,
        border: Border(
          top: BorderSide(color: _signatureColor.withValues(alpha: 0.25)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      // Essential missing keyboard keys first on mobile
                      _buildKeyButton('ESC', () => _sendKey('\x1b'), fontSize: fs),
                      _buildKeyButton('TAB', () => _sendKey('\t'), fontSize: fs),
                      const SizedBox(width: 2),
                      // Sticky modifiers: 0=off, 1=armed, 2=locked
                      _buildStickyButton('CTRL', _ctrlState, () => _cycleModifier(true), fontSize: fs),
                      const SizedBox(width: 4),
                      _buildStickyButton('ALT', _altState, () => _cycleModifier(false), fontSize: fs),
                      const SizedBox(width: 6),
                      // Arrow navigation
                      _buildKeyButton('↑', () => _sendKey('\x1b[A'), fontSize: fs),
                      _buildKeyButton('↓', () => _sendKey('\x1b[B'), fontSize: fs),
                      _buildKeyButton('←', () => _sendKey('\x1b[D'), fontSize: fs),
                      _buildKeyButton('→', () => _sendKey('\x1b[C'), fontSize: fs),
                      const SizedBox(width: 6),
                      // Common shell symbols & control keys
                      _buildKeyButton('|', () => _sendKey('|'), fontSize: fs),
                      _buildKeyButton('/', () => _sendKey('/'), fontSize: fs),
                      _buildKeyButton('~', () => _sendKey('~'), fontSize: fs),
                      _buildKeyButton('-', () => _sendKey('-'), fontSize: fs),
                      _buildKeyButton('^C', () => _sendKey('\x03'), color: Colors.redAccent.shade100, fontSize: fs),
                      _buildKeyButton('^D', () => _sendKey('\x04'), fontSize: fs),
                      _buildKeyButton('^Z', () => _sendKey('\x1a'), fontSize: fs),
                      const SizedBox(width: 6),
                      // Trackpad toggle
                      _buildToggleButton(
                        icon: Icons.touch_app,
                        label: 'TRACKPAD',
                        active: _trackpadOpen,
                        onTap: () => setState(() => _trackpadOpen = !_trackpadOpen),
                        fontSize: fs,
                      ),
                      const SizedBox(width: 4),
                      // Parameterized Snippets Palette button
                      _buildActionButton(
                        icon: Icons.code,
                        label: 'SNIPPETS',
                        onTap: () => SnippetPaletteModal.show(context, _executeCommand),
                        color: Colors.purpleAccent.shade100,
                        fontSize: fs,
                      ),
                    ],
                  ),
                ),
              ),
              if (isCompact && hasRemoteHost) ...[
                Container(
                  width: 1,
                  height: 24,
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  color: Colors.white24,
                ),
                _buildActionButton(
                  icon: Icons.folder_shared_outlined,
                  label: 'SFTP',
                  onTap: () => _openHostSftp(activeTab.host),
                  color: _signatureColor,
                  borderColor: _signatureColor.withValues(alpha: 0.5),
                  fontSize: fs,
                ),
                if (widget.onOpenHostTunnels != null) ...[
                  const SizedBox(width: 4),
                  _buildActionButton(
                    icon: Icons.alt_route,
                    label: 'Tunnels',
                    onTap: () => _openHostTunnels(activeTab.host),
                    color: _signatureColor,
                    borderColor: _signatureColor.withValues(alpha: 0.5),
                    fontSize: fs,
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStickyButton(String label, int state, VoidCallback onTap, {required double fontSize}) {
    Color bg = const Color(0xFF242C3D);
    Color border = Colors.blueGrey.shade800;
    Color textColor = Colors.white70;

    if (state == 1) {
      // Armed (Single-shot)
      bg = _signatureColor;
      border = _signatureColor;
      textColor = Colors.black;
    } else if (state == 2) {
      // Locked (Persistent)
      bg = Colors.amberAccent.shade700;
      border = Colors.amberAccent;
      textColor = Colors.black;
    }

    return Tooltip(
      message: state == 0 ? 'Tap: Arm $label (single-shot)' : (state == 1 ? 'Tap: Lock $label (persistent)' : 'Tap: Turn off $label'),
      child: InkWell(
        onTap: () {
          HapticFeedback.lightImpact();
          onTap();
        },
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.bold,
                  color: textColor,
                ),
              ),
              if (state == 2) ...[
                const SizedBox(width: 3),
                const Icon(Icons.lock, size: 12, color: Colors.black),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildToggleButton({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
    required double fontSize,
  }) {
    return InkWell(
      onTap: () {
        HapticFeedback.lightImpact();
        onTap();
      },
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: active ? _signatureColor.withValues(alpha: 0.22) : const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: active ? _signatureColor : Colors.blueGrey.shade800),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: active ? _signatureColor : Colors.white60),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.bold,
                color: active ? Colors.white : Colors.white70,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    required double fontSize,
    Color? color,
    Color? borderColor,
  }) {
    return InkWell(
      onTap: () {
        HapticFeedback.lightImpact();
        onTap();
      },
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: borderColor ?? Colors.blueGrey.shade800),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color ?? _signatureColor),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.bold,
                color: color ?? Colors.white70,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKeyButton(String label, VoidCallback onTap, {required double fontSize, Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: InkWell(
        onTap: () {
          HapticFeedback.lightImpact();
          onTap();
        },
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF1E2433),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.blueGrey.shade800),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w600,
              color: color ?? Colors.white70,
            ),
          ),
        ),
      ),
    );
  }
}
