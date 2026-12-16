import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/models.dart';
import '../services/device_lock_service.dart';
import '../services/ipc_client.dart';
import '../services/results_cache_service.dart';
import '../services/security_alerts_service.dart';
import '../services/security_service.dart';
import '../widgets/secure_keypad.dart';
import 'diagnostic_dialog.dart';
import 'save_report.dart';
import 'setup_key_dialog.dart';
import 'terminal_screen.dart';

class VaultView extends StatefulWidget {
  final TermaxalClient client;
  final VoidCallback onTunnelsChanged;
  final int initialTabIndex;
  final void Function(String target)? onOpenHostTerminal;
  final void Function(String target)? onOpenHostSftp;
  final void Function(String target)? onOpenHostTunnels;

  const VaultView({
    super.key,
    required this.client,
    required this.onTunnelsChanged,
    this.initialTabIndex = 1,
    this.onOpenHostTerminal,
    this.onOpenHostSftp,
    this.onOpenHostTunnels,
  });

  @override
  State<VaultView> createState() => _VaultViewState();
}

class _VaultViewState extends State<VaultView>
    with SingleTickerProviderStateMixin, AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  @override
  bool get wantKeepAlive => true;

  VaultStatus? _status;
  VaultData? _data;
  VaultSyncStatus? _syncStatus;
  List<SshKeyInfo> _keys = [];
  DesktopScanReport? _desktopScan;
  bool _deviceLockAvailable = false;
  bool _deviceLockEnrolled = false;
  bool _authenticatingDeviceLock = false;
  bool _autoUnlockAttempted = false;
  DeviceSecurityPosture _posture = const DeviceSecurityPosture();
  bool _postureDismissed = false;
  bool _isLoading = false;
  String? _error;
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _desktopScan = ResultsCacheService.desktopScan;
    _tabController = TabController(
      length: 5,
      vsync: this,
      initialIndex: widget.initialTabIndex.clamp(0, 4),
    );
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tabController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !_authenticatingDeviceLock) {
      if (_status?.unlocked == true) {
        widget.client.vaultLock().then((_) {
          if (mounted) _load();
        }).catchError((_) {});
      }
    } else if (state == AppLifecycleState.resumed) {
      SecurityService.getPosture().then((p) {
        if (mounted) setState(() => _posture = p);
      });
    }
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });

    try {
      SecurityAlertsService.loadSync();
      final s = await widget.client.getVaultStatus();
      VaultData? d;
      VaultSyncStatus? syncSt;
      List<SshKeyInfo> loadedKeys = [];
      DesktopScanReport? scan;

      try {
        syncSt = await widget.client.vaultSyncStatus();
      } catch (_) {}

      try {
        loadedKeys = await widget.client.listKeys();
      } catch (_) {}

      try {
        scan = await widget.client.importScanDesktop();
      } catch (_) {}

      if (s.unlocked) {
        d = await widget.client.vaultList();
      }
      final lockAvail = await DeviceLockService.isDeviceLockAvailable();
      final lockEnrolled = lockAvail ? await DeviceLockService.hasEnrolledPassphrase() : false;
      final posture = await SecurityService.getPosture();
      if (scan != null) {
        ResultsCacheService.setDesktopScan(scan);
      }
      if (!mounted) return;
      setState(() {
        _status = s;
        _data = d;
        _syncStatus = syncSt;
        _keys = loadedKeys;
        _desktopScan = scan ?? ResultsCacheService.desktopScan;
        _deviceLockAvailable = lockAvail;
        _deviceLockEnrolled = lockEnrolled;
        _posture = posture;
        _isLoading = false;
      });
      if (!_autoUnlockAttempted &&
          s.initialized &&
          !s.unlocked &&
          lockAvail &&
          lockEnrolled) {
        _autoUnlockAttempted = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _status?.initialized == true && _status?.unlocked == false) {
            _unlockVault();
          }
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _unlockVault() async {
    if (_deviceLockAvailable && _deviceLockEnrolled) {
      _authenticatingDeviceLock = true;
      try {
        final pass = await DeviceLockService.unlockWithDeviceLock();
        if (pass != null && pass.isNotEmpty) {
          await widget.client.vaultUnlock(pass);
          _load();
          return;
        }
        // User cancelled device lock prompt — fall back to backup passphrase dialog.
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Device lock unlock failed: $e')),
          );
        }
        await _load();
      } finally {
        _authenticatingDeviceLock = false;
      }
    }
    if (mounted) _showUnlockDialog();
  }

  Future<void> _unlockWithDeviceLock(BuildContext dialogCtx) async {
    _authenticatingDeviceLock = true;
    try {
      final pass = await DeviceLockService.unlockWithDeviceLock();
      if (pass == null || pass.isEmpty) return;
      if (dialogCtx.mounted) Navigator.pop(dialogCtx);
      await widget.client.vaultUnlock(pass);
      _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Device lock unlock failed: $e')),
      );
      _load();
    } finally {
      _authenticatingDeviceLock = false;
    }
  }

  void _showUnlockDialog() {
    final passCtrl = TextEditingController();
    final canUseDeviceLock = _deviceLockAvailable && _deviceLockEnrolled;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E2430),
        title: const Text('Unlock Configuration Vault'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (canUseDeviceLock) ...[
                FilledButton.icon(
                  icon: const Icon(Icons.fingerprint),
                  label: const Text('Unlock with Device Lock'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF99AEBB),
                    foregroundColor: Colors.black87,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  onPressed: () => _unlockWithDeviceLock(ctx),
                ),
                const SizedBox(height: 14),
                const Row(
                  children: [
                    Expanded(child: Divider(color: Colors.white24)),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: Text('or backup passphrase', style: TextStyle(fontSize: 12, color: Colors.white54)),
                    ),
                    Expanded(child: Divider(color: Colors.white24)),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: passCtrl,
                decoration: InputDecoration(
                  labelText: canUseDeviceLock ? 'Backup Passphrase' : 'Master Passphrase',
                  suffixIcon: IconButton(
                    tooltip: 'Enter with Secure In-App Keypad',
                    icon: const Icon(Icons.dialpad, size: 18, color: Color(0xFF99AEBB)),
                    onPressed: () async {
                      final entered = await showSecureKeypadDialog(
                        ctx,
                        title: canUseDeviceLock ? 'Backup Passphrase' : 'Master Passphrase',
                        initialValue: passCtrl.text,
                      );
                      if (entered != null) passCtrl.text = entered;
                    },
                  ),
                ),
                obscureText: true,
                enableIMEPersonalizedLearning: false,
                enableSuggestions: false,
                autocorrect: false,
                autofillHints: const [],
                autofocus: !canUseDeviceLock,
                onSubmitted: (_) async {
                  final pass = passCtrl.text;
                  if (pass.isEmpty) return;
                  Navigator.pop(ctx);
                  try {
                    await widget.client.vaultUnlock(pass);
                    _load();
                  } catch (e) {
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Failed to unlock: $e')),
                    );
                  }
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final pass = passCtrl.text;
              if (pass.isEmpty) return;
              Navigator.pop(ctx);
              try {
                await widget.client.vaultUnlock(pass);
                _load();
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Failed to unlock: $e')),
                );
              }
            },
            child: const Text('Unlock'),
          ),
        ],
      ),
    );
  }

  void _showInitDialog() {
    final pass1 = TextEditingController();
    final pass2 = TextEditingController();
    bool useDeviceLock = _deviceLockAvailable;
    bool obscureBackup = true;
    bool busy = false;
    String? dialogError;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xFF1E2430),
          title: const Text('Initialize E2EE Vault'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_deviceLockAvailable) ...[
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      activeTrackColor: const Color(0xFF99AEBB),
                      title: const Text(
                        'Unlock with Device Lock',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white),
                      ),
                      subtitle: const Text(
                        'Use biometric, PIN, or pattern on this device, with passphrase below as backup.',
                        style: TextStyle(fontSize: 12, color: Colors.white60),
                      ),
                      value: useDeviceLock,
                      onChanged: busy
                          ? null
                          : (val) => setDialogState(() {
                                useDeviceLock = val;
                                dialogError = null;
                              }),
                    ),
                    const SizedBox(height: 8),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          useDeviceLock ? 'Backup Passphrase' : 'Master Passphrase',
                          style: const TextStyle(fontSize: 12, color: Colors.white70),
                        ),
                      ),
                      if (useDeviceLock) ...[
                        TextButton.icon(
                          icon: const Icon(Icons.auto_awesome, size: 14),
                          label: const Text('Generate', style: TextStyle(fontSize: 12)),
                          onPressed: busy
                              ? null
                              : () {
                                  final generated = DeviceLockService.generateBackupPassphrase();
                                  pass1.text = generated;
                                  pass2.text = generated;
                                  setDialogState(() {
                                    obscureBackup = false;
                                    dialogError = null;
                                  });
                                },
                        ),
                        if (pass1.text.isNotEmpty)
                          IconButton(
                            tooltip: 'Copy backup passphrase (auto-clears in 20s)',
                            icon: const Icon(Icons.copy, size: 16, color: Color(0xFF99AEBB)),
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(this.context);
                              await SecurityService.copySensitive(pass1.text);
                              messenger.showSnackBar(
                                const SnackBar(
                                  content: Text('Backup passphrase copied (auto-clears in 20s).'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            },
                          ),
                      ],
                    ],
                  ),
                  TextField(
                    controller: pass1,
                    enabled: !busy,
                    enableIMEPersonalizedLearning: false,
                    enableSuggestions: false,
                    autocorrect: false,
                    autofillHints: const [],
                    decoration: InputDecoration(
                      labelText: useDeviceLock ? 'Backup Passphrase' : 'Master Passphrase',
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Secure In-App Keypad',
                            icon: const Icon(Icons.dialpad, size: 18, color: Color(0xFF99AEBB)),
                            onPressed: busy
                                ? null
                                : () async {
                                    final entered = await showSecureKeypadDialog(
                                      ctx,
                                      title: useDeviceLock ? 'Backup Passphrase' : 'Master Passphrase',
                                      initialValue: pass1.text,
                                    );
                                    if (entered != null) {
                                      pass1.text = entered;
                                      pass2.text = entered;
                                    }
                                  },
                          ),
                          IconButton(
                            icon: Icon(
                              obscureBackup ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                              size: 18,
                            ),
                            onPressed: () => setDialogState(() => obscureBackup = !obscureBackup),
                          ),
                        ],
                      ),
                    ),
                    obscureText: obscureBackup,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: pass2,
                    enabled: !busy,
                    enableIMEPersonalizedLearning: false,
                    enableSuggestions: false,
                    autocorrect: false,
                    autofillHints: const [],
                    decoration: InputDecoration(
                      labelText: useDeviceLock ? 'Confirm Backup Passphrase' : 'Confirm Passphrase',
                    ),
                    obscureText: obscureBackup,
                  ),
                  if (dialogError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      dialogError!,
                      style: const TextStyle(color: Color(0xFFFF8B8B), fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      if (pass1.text.isEmpty) {
                        setDialogState(() => dialogError = 'Passphrase cannot be empty.');
                        return;
                      }
                      if (pass1.text != pass2.text) {
                        setDialogState(() => dialogError = 'Passphrases do not match.');
                        return;
                      }
                      setDialogState(() {
                        busy = true;
                        dialogError = null;
                      });
                      try {
                        if (useDeviceLock) {
                          final enrolled = await DeviceLockService.enrollWithDeviceLock(pass1.text);
                          if (!enrolled) {
                            if (ctx.mounted) {
                              setDialogState(() {
                                busy = false;
                                dialogError = 'Device lock verification was cancelled.';
                              });
                            }
                            return;
                          }
                        } else {
                          await DeviceLockService.clearDeviceLock();
                        }
                        await widget.client.vaultInit(pass1.text);
                        if (ctx.mounted) Navigator.pop(ctx);
                        _load();
                      } catch (e) {
                        if (ctx.mounted) {
                          setDialogState(() {
                            busy = false;
                            dialogError = 'Failed to initialize vault: $e';
                          });
                        }
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Initialize'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _lock() async {
    try {
      await widget.client.vaultLock();
      _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to lock: $e')),
      );
    }
  }

  Future<void> _applyPreset(String name) async {
    try {
      final res = await widget.client.vaultApplyPreset(name);
      widget.onTunnelsChanged();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Successfully applied preset "$name" (${res.length} tunnels started)'),
          backgroundColor: Colors.teal.shade700,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to apply preset: $e')),
      );
    }
  }

  static const Color _signature = Color(0xFF99AEBB);

  String _hostTarget(VaultHost h) {
    if (h.hostname.isNotEmpty) {
      final userPrefix = (h.user != null && h.user!.isNotEmpty) ? '${h.user}@' : '';
      return h.port == 22 ? '$userPrefix${h.hostname}' : '$userPrefix${h.hostname}:${h.port}';
    }
    return h.alias;
  }

  void _openHostTerminal(VaultHost h) {
    final cb = widget.onOpenHostTerminal;
    if (cb != null) {
      cb(_hostTarget(h));
      return;
    }
    _connectToHost(h);
  }

  ({String user, String host, int port, String identity, String alias})? _parseSingleServerInput(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('ssh://')) {
      final uris = _previewSshUris(trimmed);
      return uris.isNotEmpty ? uris.first : null;
    }
    if (trimmed.startsWith('ssh ')) {
      trimmed = trimmed.substring(4).trim();
    }
    if (trimmed.isEmpty) return null;
    String user = '';
    String hostPort = trimmed;
    final at = trimmed.lastIndexOf('@');
    if (at >= 0) {
      user = trimmed.substring(0, at).trim();
      hostPort = trimmed.substring(at + 1).trim();
    }
    String host = hostPort;
    int port = 22;
    if (hostPort.startsWith('[')) {
      final close = hostPort.indexOf(']');
      if (close > 1) {
        host = hostPort.substring(1, close);
        final rest = hostPort.substring(close + 1);
        if (rest.startsWith(':')) {
          final p = int.tryParse(rest.substring(1));
          if (p != null && p > 0 && p <= 65535) port = p;
        }
      }
    } else {
      final colon = hostPort.lastIndexOf(':');
      if (colon > 0 && hostPort.indexOf(':') == colon) {
        final p = int.tryParse(hostPort.substring(colon + 1));
        if (p != null && p > 0 && p <= 65535) {
          host = hostPort.substring(0, colon);
          port = p;
        }
      }
    }
    host = host.trim();
    if (host.isEmpty) return null;
    return (user: user, host: host, port: port, identity: '', alias: host);
  }

  String _buildHostShOneLiner(SshKeyInfo key, {int port = 22}) {
    final pubKey = key.publicKey;
    final doubleEscapedPub = pubKey
        .replaceAll('\\', '\\\\')
        .replaceAll('"', '\\"')
        .replaceAll('\$', '\\\$')
        .replaceAll('`', '\\`')
        .replaceAll("'", "'\"'\"'");
    final pubParts = pubKey.trim().split(RegExp(r'\s+'));
    final keyBlob = pubParts.length >= 2 ? '${pubParts[0]} ${pubParts[1]}' : pubKey.trim();
    final doubleEscapedBlob = keyBlob
        .replaceAll('\\', '\\\\')
        .replaceAll('"', '\\"')
        .replaceAll('\$', '\\\$')
        .replaceAll('`', '\\`')
        .replaceAll("'", "'\"'\"'");
    final idQuery = Uri.encodeComponent(key.name);
    return "sh -c 'umask 077; U=\"\${SUDO_USER:-}\"; "
        "if [ -z \"\$U\" ] || [ \"\$U\" = \"root\" ]; then _LN=\$(logname 2>/dev/null || true); [ -n \"\$_LN\" ] && [ \"\$_LN\" != \"root\" ] && U=\"\$_LN\"; fi; "
        "[ -z \"\$U\" ] && U=\$(id -un 2>/dev/null || whoami); UID_N=\$(id -u 2>/dev/null || echo \"\"); "
        "H=\$(getent passwd \"\$U\" 2>/dev/null | cut -d: -f6); "
        "[ -z \"\$H\" ] && H=\$(eval printf \"%s\" \"~\$U\" 2>/dev/null); [ -z \"\$H\" ] && H=\"\$HOME\"; "
        "D=\"\$H/.ssh\"; AK=\"\$D/authorized_keys\"; "
        "TP=\"$doubleEscapedPub\"; TB=\"$doubleEscapedBlob\"; "
        "_run_install() { "
        "DI=\"\"; DA=\"\"; AI=\"\"; AA=\"\"; D_CF=\"\"; A_CF=\"\"; CREATED_D=0; CREATED_AK=0; "
        "_restore() { [ \"\$CREATED_AK\" -eq 1 ] && rm -f \"\$AK\" 2>/dev/null || true; "
        "[ \"\$CREATED_D\" -eq 1 ] && rmdir \"\$D\" 2>/dev/null || true; "
        "[ -n \"\$AI\" ] && chattr +i \"\$AK\" 2>/dev/null || true; [ -n \"\$AA\" ] && chattr +a \"\$AK\" 2>/dev/null || true; "
        "[ -n \"\$DI\" ] && chattr +i \"\$D\" 2>/dev/null || true; [ -n \"\$DA\" ] && chattr +a \"\$D\" 2>/dev/null || true; "
        "[ -n \"\$A_CF\" ] && chflags \"\$A_CF\" \"\$AK\" 2>/dev/null || true; [ -n \"\$D_CF\" ] && chflags \"\$D_CF\" \"\$D\" 2>/dev/null || true; }; "
        "_fail() { _restore; _ERR=\"\$1\"; return 1; }; "
        "if [ \"\$(id -u)\" -eq 0 ]; then "
        "if command -v chattr >/dev/null 2>&1 && command -v lsattr >/dev/null 2>&1; then "
        "D_A=\$(lsattr -d \"\$D\" 2>/dev/null | cut -d\" \" -f1); "
        "case \"\$D_A\" in *i*) DI=1; chattr -i \"\$D\" 2>/dev/null || _fail \"cannot clear +i on \$D\";; esac; "
        "case \"\$D_A\" in *a*) DA=1; chattr -a \"\$D\" 2>/dev/null || _fail \"cannot clear +a on \$D\";; esac; "
        "AK_A=\$(lsattr \"\$AK\" 2>/dev/null | cut -d\" \" -f1); "
        "case \"\$AK_A\" in *i*) AI=1; chattr -i \"\$AK\" 2>/dev/null || _fail \"cannot clear +i on \$AK\";; esac; "
        "case \"\$AK_A\" in *a*) AA=1; chattr -a \"\$AK\" 2>/dev/null || _fail \"cannot clear +a on \$AK\";; esac; "
        "elif command -v chflags >/dev/null 2>&1; then "
        "D_O=\$(ls -ldO \"\$D\" 2>/dev/null | awk \"{print \\\$5}\"); "
        "case \"\$D_O\" in *schg*) D_CF=\"schg\"; chflags noschg \"\$D\" 2>/dev/null || _fail \"cannot clear schg on \$D\";; *uchg*) D_CF=\"uchg\"; chflags nouchg \"\$D\" 2>/dev/null || _fail \"cannot clear uchg on \$D\";; esac; "
        "AK_O=\$(ls -ldO \"\$AK\" 2>/dev/null | awk \"{print \\\$5}\"); "
        "case \"\$AK_O\" in *schg*) A_CF=\"schg\"; chflags noschg \"\$AK\" 2>/dev/null || _fail \"cannot clear schg on \$AK\";; *uchg*) A_CF=\"uchg\"; chflags nouchg \"\$AK\" 2>/dev/null || _fail \"cannot clear uchg on \$AK\";; esac; "
        "fi; fi; "
        "if [ -f \"\$AK\" ] && grep -qF \"\$TB\" \"\$AK\" 2>/dev/null; then "
        "[ -n \"\$AI\" ] && chattr +i \"\$AK\" 2>/dev/null || true; [ -n \"\$AA\" ] && chattr +a \"\$AK\" 2>/dev/null || true; "
        "[ -n \"\$DI\" ] && chattr +i \"\$D\" 2>/dev/null || true; [ -n \"\$DA\" ] && chattr +a \"\$D\" 2>/dev/null || true; "
        "[ -n \"\$A_CF\" ] && chflags \"\$A_CF\" \"\$AK\" 2>/dev/null || true; [ -n \"\$D_CF\" ] && chflags \"\$D_CF\" \"\$D\" 2>/dev/null || true; return 0; fi; "
        "if [ ! -d \"\$D\" ]; then (mkdir -p \"\$D\" 2>/dev/null && CREATED_D=1) || { _fail \"cannot create \$D\"; return 1; }; "
        "chmod 700 \"\$D\" 2>/dev/null || { _fail \"cannot chmod 700 \$D\"; return 1; }; "
        "else case \"\$(ls -ld \"\$D\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"\$D\" 2>/dev/null || { _fail \"cannot tighten permissions on \$D\"; return 1; };; esac; fi; "
        "if [ ! -f \"\$AK\" ]; then (touch \"\$AK\" 2>/dev/null && CREATED_AK=1) || { _fail \"cannot create \$AK\"; return 1; }; "
        "chmod 600 \"\$AK\" 2>/dev/null || { _fail \"cannot chmod 600 \$AK\"; return 1; }; "
        "else case \"\$(ls -ld \"\$AK\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"\$AK\" 2>/dev/null || { _fail \"cannot tighten permissions on \$AK\"; return 1; };; esac; fi; "
        "[ -w \"\$AK\" ] || { _fail \"\$AK is not writable\"; return 1; }; "
        "{ [ -s \"\$AK\" ] && [ -n \"\$(tail -c1 \"\$AK\" 2>/dev/null)\" ] && printf \"\\n\" >> \"\$AK\"; "
        "printf \"%s\\n\" \"\$TP\" >> \"\$AK\"; } 2>/dev/null || { _fail \"failed to append to \$AK\"; return 1; }; "
        "[ \"\$(id -u)\" -eq 0 ] && [ \"\$U\" != \"root\" ] && chown \"\$U:\" \"\$D\" \"\$AK\" 2>/dev/null || true; "
        "(command -v restorecon >/dev/null 2>&1 && restorecon -F \"\$D\" \"\$AK\" >/dev/null 2>&1) || true; "
        "[ -n \"\$AI\" ] && chattr +i \"\$AK\" 2>/dev/null || true; [ -n \"\$AA\" ] && chattr +a \"\$AK\" 2>/dev/null || true; "
        "[ -n \"\$DI\" ] && chattr +i \"\$D\" 2>/dev/null || true; [ -n \"\$DA\" ] && chattr +a \"\$D\" 2>/dev/null || true; "
        "[ -n \"\$A_CF\" ] && chflags \"\$A_CF\" \"\$AK\" 2>/dev/null || true; [ -n \"\$D_CF\" ] && chflags \"\$D_CF\" \"\$D\" 2>/dev/null || true; "
        "return 0; }; "
        "_diag() { "
        "H_LS=\$(ls -ld \"\$H\" 2>&1 || true); D_LS=\$(ls -ld \"\$D\" 2>&1 || true); AK_LS=\$(ls -ld \"\$AK\" 2>&1 || true); "
        "D_ATTR=\$( (lsattr -d \"\$D\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"\$D\" 2>/dev/null | awk \"{print \\\$5}\") || true ); "
        "AK_ATTR=\$( (lsattr \"\$AK\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"\$AK\" 2>/dev/null | awk \"{print \\\$5}\") || true ); "
        "printf \"[termaxal] Key install aborted (partial changes reversed): %s\\n  user=%s (uid=%s) home: %s\\n  ssh_dir: %s (attr=%s)\\n  auth_keys: %s (attr=%s)\\n\" "
        "\"\$1\" \"\$U\" \"\$UID_N\" \"\$H_LS\" \"\$D_LS\" \"\${D_ATTR:-n/a}\" \"\$AK_LS\" \"\${AK_ATTR:-n/a}\" >&2; "
        "exit 1; }; "
        "if [ -f \"\$AK\" ] && grep -qF \"\$TB\" \"\$AK\" 2>/dev/null; then :; "
        "elif _run_install; then :; "
        "elif [ \"\$UID_N\" != \"0\" ] && command -v sudo >/dev/null 2>&1; then "
        "printf \"[termaxal] %s; invoking sudo for surgical update...\\n\" \"\$_ERR\" >&2; "
        "sudo env TP=\"\$TP\" TB=\"\$TB\" U=\"\$U\" sh -c \"umask 077; U=\\\"\${U:-\${SUDO_USER:-\$(whoami)}}\\\"; UID_N=\$(id -u 2>/dev/null || echo \\\"\\\"); "
        "H=\$(getent passwd \\\"\$U\\\" 2>/dev/null | cut -d: -f6); [ -z \\\"\$H\\\" ] && H=\$(eval printf \\\"%s\\\" \\\"~\$U\\\" 2>/dev/null); [ -z \\\"\$H\\\" ] && H=\\\"\$HOME\\\"; "
        "D=\\\"\$H/.ssh\\\"; AK=\\\"\$D/authorized_keys\\\"; DI=\\\"\\\"; DA=\\\"\\\"; AI=\\\"\\\"; AA=\\\"\\\"; D_CF=\\\"\\\"; A_CF=\\\"\\\"; CREATED_D=0; CREATED_AK=0; "
        "_restore() { [ \\\"\$CREATED_AK\\\" -eq 1 ] && rm -f \\\"\$AK\\\" 2>/dev/null || true; "
        "[ \\\"\$CREATED_D\\\" -eq 1 ] && rmdir \\\"\$D\\\" 2>/dev/null || true; "
        "[ -n \\\"\$AI\\\" ] && chattr +i \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$AA\\\" ] && chattr +a \\\"\$AK\\\" 2>/dev/null || true; "
        "[ -n \\\"\$DI\\\" ] && chattr +i \\\"\$D\\\" 2>/dev/null || true; [ -n \\\"\$DA\\\" ] && chattr +a \\\"\$D\\\" 2>/dev/null || true; "
        "[ -n \\\"\$A_CF\\\" ] && chflags \\\"\$A_CF\\\" \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$D_CF\\\" ] && chflags \\\"\$D_CF\\\" \\\"\$D\\\" 2>/dev/null || true; }; "
        "_sdiag() { _restore; H_LS=\$(ls -ld \\\"\$H\\\" 2>&1 || true); D_LS=\$(ls -ld \\\"\$D\\\" 2>&1 || true); AK_LS=\$(ls -ld \\\"\$AK\\\" 2>&1 || true); "
        "D_ATTR=\$( (lsattr -d \\\"\$D\\\" 2>/dev/null | cut -d\\\" \\\" -f1) || (ls -ldO \\\"\$D\\\" 2>/dev/null | awk \\\"{print \\\\\\\$5}\\\") || true ); "
        "AK_ATTR=\$( (lsattr \\\"\$AK\\\" 2>/dev/null | cut -d\\\" \\\" -f1) || (ls -ldO \\\"\$AK\\\" 2>/dev/null | awk \\\"{print \\\\\\\$5}\\\") || true ); "
        "printf \\\"[termaxal] Key install aborted under sudo (partial changes reversed): %s\\\\n  user=%s (uid=%s) home: %s\\\\n  ssh_dir: %s (attr=%s)\\\\n  auth_keys: %s (attr=%s)\\\\n\\\" "
        "\\\"\$1\\\" \\\"\$U\\\" \\\"\$UID_N\\\" \\\"\$H_LS\\\" \\\"\$D_LS\\\" \\\"\${D_ATTR:-n/a}\\\" \\\"\$AK_LS\\\" \\\"\${AK_ATTR:-n/a}\\\" >&2; exit 1; }; "
        "if command -v chattr >/dev/null 2>&1 && command -v lsattr >/dev/null 2>&1; then "
        "D_A=\$(lsattr -d \\\"\$D\\\" 2>/dev/null | cut -d\\\" \\\" -f1); "
        "case \\\"\$D_A\\\" in *i*) DI=1; chattr -i \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot clear +i on \$D\\\";; esac; "
        "case \\\"\$D_A\\\" in *a*) DA=1; chattr -a \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot clear +a on \$D\\\";; esac; "
        "AK_A=\$(lsattr \\\"\$AK\\\" 2>/dev/null | cut -d\\\" \\\" -f1); "
        "case \\\"\$AK_A\\\" in *i*) AI=1; chattr -i \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot clear +i on \$AK\\\";; esac; "
        "case \\\"\$AK_A\\\" in *a*) AA=1; chattr -a \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot clear +a on \$AK\\\";; esac; "
        "elif command -v chflags >/dev/null 2>&1; then "
        "D_O=\$(ls -ldO \\\"\$D\\\" 2>/dev/null | awk \\\"{print \\\\\\\$5}\\\"); "
        "case \\\"\$D_O\\\" in *schg*) D_CF=\\\"schg\\\"; chflags noschg \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot clear schg on \$D\\\";; *uchg*) D_CF=\\\"uchg\\\"; chflags nouchg \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot clear uchg on \$D\\\";; esac; "
        "AK_O=\$(ls -ldO \\\"\$AK\\\" 2>/dev/null | awk \\\"{print \\\\\\\$5}\\\"); "
        "case \\\"\$AK_O\\\" in *schg*) A_CF=\\\"schg\\\"; chflags noschg \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot clear schg on \$AK\\\";; *uchg*) A_CF=\\\"uchg\\\"; chflags nouchg \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot clear uchg on \$AK\\\";; esac; fi; "
        "if [ -f \\\"\$AK\\\" ] && grep -qF \\\"\$TB\\\" \\\"\$AK\\\" 2>/dev/null; then "
        "[ -n \\\"\$AI\\\" ] && chattr +i \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$AA\\\" ] && chattr +a \\\"\$AK\\\" 2>/dev/null || true; "
        "[ -n \\\"\$DI\\\" ] && chattr +i \\\"\$D\\\" 2>/dev/null || true; [ -n \\\"\$DA\\\" ] && chattr +a \\\"\$D\\\" 2>/dev/null || true; "
        "[ -n \\\"\$A_CF\\\" ] && chflags \\\"\$A_CF\\\" \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$D_CF\\\" ] && chflags \\\"\$D_CF\\\" \\\"\$D\\\" 2>/dev/null || true; exit 0; fi; "
        "if [ ! -d \\\"\$D\\\" ]; then (mkdir -p \\\"\$D\\\" 2>/dev/null && CREATED_D=1) || _sdiag \\\"cannot create \$D\\\"; chmod 700 \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot chmod 700 \$D\\\"; "
        "else case \\\"\$(ls -ld \\\"\$D\\\" 2>/dev/null)\\\" in ?????w*|????????w*) chmod go-w \\\"\$D\\\" 2>/dev/null || _sdiag \\\"cannot tighten permissions on \$D\\\";; esac; fi; "
        "if [ ! -f \\\"\$AK\\\" ]; then (touch \\\"\$AK\\\" 2>/dev/null && CREATED_AK=1) || _sdiag \\\"cannot create \$AK\\\"; chmod 600 \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot chmod 600 \$AK\\\"; "
        "else case \\\"\$(ls -ld \\\"\$AK\\\" 2>/dev/null)\\\" in ?????w*|????????w*) chmod go-w \\\"\$AK\\\" 2>/dev/null || _sdiag \\\"cannot tighten permissions on \$AK\\\";; esac; fi; "
        "{ [ -s \\\"\$AK\\\" ] && [ -n \\\"\$(tail -c1 \\\"\$AK\\\" 2>/dev/null)\\\" ] && printf \\\"\\\\n\\\" >> \\\"\$AK\\\"; printf \\\"%s\\\\n\\\" \\\"\$TP\\\" >> \\\"\$AK\\\"; } 2>/dev/null || _sdiag \\\"failed to append to \$AK\\\"; "
        "[ \\\"\$U\\\" != \\\"root\\\" ] && chown \\\"\$U:\\\" \\\"\$D\\\" \\\"\$AK\\\" 2>/dev/null || true; "
        "(command -v restorecon >/dev/null 2>&1 && restorecon -F \\\"\$D\\\" \\\"\$AK\\\" >/dev/null 2>&1) || true; "
        "[ -n \\\"\$AI\\\" ] && chattr +i \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$AA\\\" ] && chattr +a \\\"\$AK\\\" 2>/dev/null || true; "
        "[ -n \\\"\$DI\\\" ] && chattr +i \\\"\$D\\\" 2>/dev/null || true; [ -n \\\"\$DA\\\" ] && chattr +a \\\"\$D\\\" 2>/dev/null || true; "
        "[ -n \\\"\$A_CF\\\" ] && chflags \\\"\$A_CF\\\" \\\"\$AK\\\" 2>/dev/null || true; [ -n \\\"\$D_CF\\\" ] && chflags \\\"\$D_CF\\\" \\\"\$D\\\" 2>/dev/null || true\" || exit 1; "
        "else _diag \"\$_ERR\"; fi; "
        "_IPS=\$(hostname -I 2>/dev/null || ip -o addr show scope global 2>/dev/null | awk \"{print \\\$4}\" | cut -d/ -f1 || ifconfig 2>/dev/null | awk \"/inet / && \\\$2 != \\\"127.0.0.1\\\" {print \\\$2}\"); "
        "[ -z \"\$_IPS\" ] && _IPS=\$(hostname); "
        "for _IP in \$_IPS; do case \"\$_IP\" in 127.*|::1|fe80*) continue;; *:* ) _H=\"[\$_IP]\";; * ) _H=\"\$_IP\";; esac; "
        "echo \"ssh://\$U@\${_H}${port == 22 ? '' : ':$port'}?identity=$idQuery#\$(hostname -s)\"; done'";
  }

  Future<SshKeyInfo?> _resolveOrGenerateKey(String? selectedIdentity) async {
    var keys = _keys.where((k) => k.publicKey.isNotEmpty).toList();
    if (keys.isEmpty) {
      try {
        keys = (await widget.client.listKeys()).where((k) => k.publicKey.isNotEmpty).toList();
        if (mounted) setState(() => _keys = keys);
      } catch (_) {}
    }
    if (selectedIdentity != null && selectedIdentity.isNotEmpty) {
      for (final k in keys) {
        if (k.path == selectedIdentity || k.name == selectedIdentity) {
          return k;
        }
      }
    }
    if (keys.isNotEmpty) {
      final preferred = keys.where((k) => k.name == 'id_ed25519');
      return preferred.isNotEmpty ? preferred.first : keys.first;
    }
    final generated = await widget.client.generateKeyPair(
      algorithm: 'ed25519',
      name: 'id_ed25519',
      comment: 'user@termaxal',
    );
    await _load();
    return generated.key;
  }

  void _showAddHostDialog({VaultHost? existing, String? initialInput}) {
    final isEdit = existing != null;
    final quickCtrl = TextEditingController(text: initialInput ?? '');
    final aliasCtrl = TextEditingController(text: existing?.alias ?? '');
    final hostCtrl = TextEditingController(text: existing?.hostname ?? '');
    final portCtrl = TextEditingController(text: '${existing?.port ?? 22}');
    final userCtrl = TextEditingController(text: existing?.user ?? '');
    final keyCtrl = TextEditingController(text: existing?.identityFile ?? '');
    final tagsCtrl = TextEditingController(text: existing?.tags.join(', ') ?? '');

    bool aliasEditedManually = isEdit;
    bool busy = false;
    bool testing = false;
    String? dialogError;
    // Probe state: null (untested), 'ok', 'auth_fail', 'hostkey_untrusted', 'error'
    String? probeState;
    String? probeSummary;
    String? probeRecommendation;
    String? probeWorkingUser;
    String? oneLinerNotice;

    void applyQuickInput(String raw) {
      final uris = _previewSshUris(raw);
      if (uris.length > 1) return;
      final parsed = _parseSingleServerInput(raw);
      if (parsed == null) return;
      hostCtrl.text = parsed.host;
      portCtrl.text = '${parsed.port}';
      if (parsed.user.isNotEmpty) {
        userCtrl.text = parsed.user;
      }
      if (parsed.identity.isNotEmpty) {
        keyCtrl.text = parsed.identity;
      }
      if (!aliasEditedManually) {
        aliasCtrl.text = parsed.alias;
      }
    }

    if (!isEdit && initialInput != null && initialInput.trim().isNotEmpty) {
      applyQuickInput(initialInput);
    }

    String buildTargetString() {
      final hostname = hostCtrl.text.trim();
      final user = userCtrl.text.trim();
      final port = int.tryParse(portCtrl.text.trim()) ?? 22;
      final userPrefix = user.isNotEmpty ? '$user@' : '';
      return port == 22 ? '$userPrefix$hostname' : '$userPrefix$hostname:$port';
    }

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final isDesktop = MediaQuery.of(dialogCtx).size.width >= 1024;
          final minFont = isDesktop ? 14.0 : 12.0;
          final multiUris = !isEdit ? _previewSshUris(quickCtrl.text) : const [];
          final isMultiUri = multiUris.length > 1;

          Future<void> runProbe() async {
            final hostname = hostCtrl.text.trim();
            if (hostname.isEmpty) {
              setDialogState(() => dialogError = 'Enter a hostname or server address.');
              return;
            }
            final port = int.tryParse(portCtrl.text.trim()) ?? 22;
            final user = userCtrl.text.trim();

            setDialogState(() {
              testing = true;
              dialogError = null;
              oneLinerNotice = null;
              probeState = null;
              probeSummary = null;
              probeRecommendation = null;
              probeWorkingUser = null;
            });

            try {
              final diag = await widget.client
                  .diagnoseConnect(
                    host: hostname,
                    port: port == 22 ? null : port,
                    user: user.isEmpty ? null : user,
                  )
                  .timeout(const Duration(seconds: 25));
              if (!dialogCtx.mounted) return;
              final workingUser = diag['working_user'] as String?;
              final rootCause = (diag['root_cause'] as String?) ?? '';
              final recommendation = (diag['recommendation'] as String?) ?? '';
              final findings = (diag['findings'] as List?)?.whereType<Map>().toList() ?? const [];
              final networkFailed = findings.any(
                (f) => f['status'] == 'fail' && const {'dns', 'tcp', 'banner'}.contains(f['step']),
              );
              final hostKeyFinding = findings.where((f) => f['step'] == 'hostkey' && f['status'] == 'fail').firstOrNull;
              final hostKeyChanged = hostKeyFinding != null &&
                  (hostKeyFinding['title']?.toString().toUpperCase().contains('CHANGED') ?? false);

              setDialogState(() {
                testing = false;
                probeWorkingUser = workingUser;
                probeRecommendation = recommendation.isNotEmpty ? recommendation : null;
                if (workingUser != null && workingUser.isNotEmpty) {
                  if (user.isEmpty) {
                    userCtrl.text = workingUser;
                  }
                  probeState = 'ok';
                  probeSummary = 'Key auth ready as $workingUser';
                } else if (networkFailed || hostKeyChanged) {
                  probeState = 'error';
                  probeSummary = rootCause.isNotEmpty ? rootCause : 'Host unreachable';
                } else if (hostKeyFinding != null) {
                  probeState = 'hostkey_untrusted';
                  probeSummary = rootCause.isNotEmpty ? rootCause : 'Host key not trusted yet';
                } else {
                  probeState = 'auth_fail';
                  probeSummary = rootCause.isNotEmpty ? rootCause : 'Key authentication failed';
                }
              });
            } catch (e) {
              if (!dialogCtx.mounted) return;
              setDialogState(() {
                testing = false;
                probeState = 'error';
                probeSummary = '$e';
              });
            }
          }

          Future<void> saveHost({bool openTerminalAfter = false}) async {
            if (isMultiUri) {
              setDialogState(() {
                busy = true;
                dialogError = null;
              });
              try {
                await _importAndSaveServerUri(quickCtrl.text);
                if (ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                if (dialogCtx.mounted) {
                  setDialogState(() {
                    busy = false;
                    dialogError = '$e';
                  });
                }
              }
              return;
            }

            final hostname = hostCtrl.text.trim();
            final alias = aliasCtrl.text.trim().isNotEmpty ? aliasCtrl.text.trim() : hostname;
            if (alias.isEmpty || hostname.isEmpty) {
              setDialogState(() => dialogError = 'Hostname is required.');
              return;
            }
            final port = int.tryParse(portCtrl.text.trim()) ?? 22;
            final user = userCtrl.text.trim().isEmpty ? null : userCtrl.text.trim();
            final key = keyCtrl.text.trim().isEmpty ? null : keyCtrl.text.trim();
            final tags = tagsCtrl.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
            final newHost = VaultHost(
              alias: alias,
              hostname: hostname,
              port: port,
              user: user,
              identityFile: key,
              tags: tags,
            );

            setDialogState(() {
              busy = true;
              dialogError = null;
            });

            try {
              if (!await _ensureVaultUnlockedForWrite()) {
                if (dialogCtx.mounted) setDialogState(() => busy = false);
                return;
              }
              await widget.client.vaultAddHost(newHost);
              if (existing != null && existing.alias != alias) {
                await widget.client.vaultRemoveHost(existing.alias);
              }
              await _load();
              if (ctx.mounted) Navigator.pop(ctx);
              if (openTerminalAfter && mounted) {
                _openHostTerminal(newHost);
              }
            } catch (e) {
              if (dialogCtx.mounted) {
                setDialogState(() {
                  busy = false;
                  dialogError = '$e';
                });
              }
            }
          }

          final showKeyInstallActions = probeState == 'auth_fail' || probeState == 'hostkey_untrusted';
          final keyOptions = <String>[
            '',
            ..._keys.map((k) => k.path),
            if (keyCtrl.text.trim().isNotEmpty &&
                !_keys.any((k) => k.path == keyCtrl.text.trim() || k.name == keyCtrl.text.trim()))
              keyCtrl.text.trim(),
          ];
          String currentKeyValue = '';
          if (keyCtrl.text.trim().isNotEmpty) {
            final matchByName = _keys.where((k) => k.name == keyCtrl.text.trim()).firstOrNull;
            currentKeyValue = matchByName?.path ?? keyCtrl.text.trim();
          }

          return AlertDialog(
            backgroundColor: const Color(0xFF1E2430),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: _signature.withValues(alpha: 0.4)),
            ),
            title: Row(
              children: [
                Icon(isEdit ? Icons.edit_outlined : Icons.add_circle_outline, color: _signature, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    isEdit ? 'Edit Host' : 'Add Host',
                    style: TextStyle(fontSize: isDesktop ? 18 : 16, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: SizedBox(
                width: 490,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!isEdit) ...[
                      TextField(
                        controller: quickCtrl,
                        enabled: !busy && !testing,
                        autofocus: true,
                        maxLines: quickCtrl.text.contains('\n') ? 4 : 1,
                        style: TextStyle(fontFamily: 'monospace', fontSize: minFont),
                        decoration: InputDecoration(
                          labelText: 'Server (user@host[:port] or ssh://...)',
                          hintText: 'ubuntu@192.168.1.50 or ssh://...',
                          labelStyle: TextStyle(fontSize: minFont),
                          suffixIcon: IconButton(
                            tooltip: 'Paste',
                            icon: const Icon(Icons.paste, size: 18, color: _signature),
                            onPressed: busy || testing
                                ? null
                                : () async {
                                    final clip = await Clipboard.getData(Clipboard.kTextPlain);
                                    final raw = clip?.text?.trim() ?? '';
                                    if (raw.isEmpty) return;
                                    final sshLines = raw
                                        .split(RegExp(r'\s+'))
                                        .where((t) => t.startsWith('ssh://'))
                                        .join('\n');
                                    final value = sshLines.isNotEmpty ? sshLines : raw;
                                    quickCtrl.text = value;
                                    applyQuickInput(value);
                                    setDialogState(() {
                                      dialogError = null;
                                      probeState = null;
                                    });
                                  },
                          ),
                        ),
                        onChanged: (val) {
                          applyQuickInput(val);
                          setDialogState(() {
                            dialogError = null;
                            probeState = null;
                          });
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (isMultiUri)
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF10141D),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: _signature.withValues(alpha: 0.4)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${multiUris.length} Server Profiles',
                              style: TextStyle(fontSize: minFont, fontWeight: FontWeight.bold, color: _signature),
                            ),
                            const SizedBox(height: 6),
                            for (int idx = 0; idx < multiUris.length; idx++) ...[
                              if (idx > 0) const Divider(height: 12, color: Colors.white12),
                              Text(
                                '${multiUris[idx].alias}${_isCgnatOrTailscaleIp(multiUris[idx].host) ? " [VPN]" : ""}',
                                style: TextStyle(fontFamily: 'monospace', fontSize: minFont, fontWeight: FontWeight.bold, color: Colors.white),
                              ),
                              Text(
                                '${multiUris[idx].user.isEmpty ? "(default)" : multiUris[idx].user}@${multiUris[idx].host}:${multiUris[idx].port}'
                                '${multiUris[idx].identity.isNotEmpty ? "  •  ${multiUris[idx].identity}" : ""}',
                                style: TextStyle(fontFamily: 'monospace', fontSize: minFont, color: _signature),
                              ),
                            ],
                          ],
                        ),
                      )
                    else ...[
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: aliasCtrl,
                              enabled: !busy,
                              style: TextStyle(fontSize: minFont),
                              decoration: InputDecoration(
                                labelText: 'Alias',
                                hintText: 'prod-db',
                                labelStyle: TextStyle(fontSize: minFont),
                              ),
                              onChanged: (_) => aliasEditedManually = true,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 1,
                            child: TextField(
                              controller: portCtrl,
                              enabled: !busy,
                              keyboardType: TextInputType.number,
                              style: TextStyle(fontFamily: 'monospace', fontSize: minFont),
                              decoration: InputDecoration(
                                labelText: 'Port',
                                labelStyle: TextStyle(fontSize: minFont),
                              ),
                              onChanged: (_) => setDialogState(() => probeState = null),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: hostCtrl,
                              enabled: !busy,
                              style: TextStyle(fontFamily: 'monospace', fontSize: minFont),
                              decoration: InputDecoration(
                                labelText: 'Hostname / IP',
                                labelStyle: TextStyle(fontSize: minFont),
                              ),
                              onChanged: (v) {
                                if (!aliasEditedManually) aliasCtrl.text = v.trim();
                                setDialogState(() {
                                  dialogError = null;
                                  probeState = null;
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: userCtrl,
                              enabled: !busy,
                              style: TextStyle(fontFamily: 'monospace', fontSize: minFont),
                              decoration: InputDecoration(
                                labelText: 'User',
                                labelStyle: TextStyle(fontSize: minFont),
                              ),
                              onChanged: (_) => setDialogState(() => probeState = null),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<String>(
                        initialValue: keyOptions.contains(currentKeyValue) ? currentKeyValue : '',
                        isExpanded: true,
                        dropdownColor: const Color(0xFF161B22),
                        style: TextStyle(color: Colors.white, fontSize: minFont),
                        decoration: InputDecoration(
                          labelText: 'SSH Key',
                          labelStyle: TextStyle(fontSize: minFont),
                        ),
                        items: [
                          DropdownMenuItem(
                            value: '',
                            child: Text('Auto / Default', style: TextStyle(fontSize: minFont, color: Colors.white70)),
                          ),
                          for (final k in _keys)
                            DropdownMenuItem(
                              value: k.path,
                              child: Text(
                                '${k.name} (${k.algorithm})',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: minFont),
                              ),
                            ),
                          if (currentKeyValue.isNotEmpty && !_keys.any((k) => k.path == currentKeyValue))
                            DropdownMenuItem(
                              value: currentKeyValue,
                              child: Text(
                                currentKeyValue,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontFamily: 'monospace', fontSize: minFont),
                              ),
                            ),
                        ],
                        onChanged: busy
                            ? null
                            : (v) {
                                keyCtrl.text = v ?? '';
                                setDialogState(() => probeState = null);
                              },
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: tagsCtrl,
                        enabled: !busy,
                        style: TextStyle(fontSize: minFont),
                        decoration: InputDecoration(
                          labelText: 'Tags (comma-separated)',
                          hintText: 'prod, k8s',
                          labelStyle: TextStyle(fontSize: minFont),
                        ),
                      ),
                      if (testing) ...[
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2, color: _signature),
                            ),
                            const SizedBox(width: 10),
                            Text('Testing SSH connection...', style: TextStyle(fontSize: minFont, color: Colors.white70)),
                          ],
                        ),
                      ],
                      if (probeState != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: probeState == 'ok'
                                ? Colors.teal.withValues(alpha: 0.14)
                                : showKeyInstallActions
                                    ? Colors.amber.withValues(alpha: 0.12)
                                    : Colors.redAccent.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: probeState == 'ok'
                                  ? Colors.tealAccent.withValues(alpha: 0.45)
                                  : showKeyInstallActions
                                      ? Colors.amberAccent.withValues(alpha: 0.45)
                                      : Colors.redAccent.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    probeState == 'ok'
                                        ? Icons.check_circle_outline
                                        : showKeyInstallActions
                                            ? Icons.vpn_key_outlined
                                            : Icons.error_outline,
                                    size: 18,
                                    color: probeState == 'ok'
                                        ? Colors.tealAccent
                                        : showKeyInstallActions
                                            ? Colors.amberAccent
                                            : const Color(0xFFFF8B8B),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      probeSummary ?? '',
                                      style: TextStyle(
                                        fontSize: minFont,
                                        fontWeight: FontWeight.w600,
                                        color: probeState == 'ok'
                                            ? Colors.tealAccent
                                            : showKeyInstallActions
                                                ? Colors.amberAccent
                                                : const Color(0xFFFF8B8B),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (probeRecommendation != null && probeState != 'ok') ...[
                                const SizedBox(height: 6),
                                Text(
                                  probeRecommendation!,
                                  style: TextStyle(fontSize: minFont, color: Colors.white70),
                                ),
                              ],
                              if (showKeyInstallActions) ...[
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.tonalIcon(
                                      icon: const Icon(Icons.vpn_key_outlined, size: 16),
                                      label: Text('Install Key (Password)', style: TextStyle(fontSize: minFont)),
                                      style: FilledButton.styleFrom(
                                        backgroundColor: _signature.withValues(alpha: 0.22),
                                        foregroundColor: Colors.white,
                                      ),
                                      onPressed: busy || testing
                                          ? null
                                          : () async {
                                              final target = buildTargetString();
                                              final res = await showSetupKeyDialog(
                                                dialogCtx,
                                                client: widget.client,
                                                initialHost: target,
                                                initialKeyNameOrPath: keyCtrl.text.trim().isNotEmpty ? keyCtrl.text.trim() : null,
                                              );
                                              if (res != null && dialogCtx.mounted) {
                                                await _load();
                                                if (!dialogCtx.mounted) return;
                                                keyCtrl.text = res.keyPath;
                                                setDialogState(() {});
                                                await runProbe();
                                              }
                                            },
                                    ),
                                    OutlinedButton.icon(
                                      icon: const Icon(Icons.copy, size: 16),
                                      label: Text('Copy Server One-Liner', style: TextStyle(fontSize: minFont)),
                                      onPressed: busy || testing
                                          ? null
                                          : () async {
                                              try {
                                                final key = await _resolveOrGenerateKey(keyCtrl.text.trim());
                                                if (key == null) return;
                                                final port = int.tryParse(portCtrl.text.trim()) ?? 22;
                                                final script = _buildHostShOneLiner(key, port: port);
                                                await Clipboard.setData(ClipboardData(text: script));
                                                if (dialogCtx.mounted) {
                                                  setDialogState(() {
                                                    oneLinerNotice = 'Copied server one-liner for ${key.name}.';
                                                  });
                                                }
                                              } catch (e) {
                                                if (dialogCtx.mounted) {
                                                  setDialogState(() => dialogError = 'Failed to build one-liner: $e');
                                                }
                                              }
                                            },
                                    ),
                                  ],
                                ),
                                if (oneLinerNotice != null) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    oneLinerNotice!,
                                    style: TextStyle(fontSize: minFont, color: _signature),
                                  ),
                                ],
                              ],
                              if (probeWorkingUser != null &&
                                  userCtrl.text.trim().isNotEmpty &&
                                  userCtrl.text.trim() != probeWorkingUser) ...[
                                const SizedBox(height: 8),
                                OutlinedButton(
                                  onPressed: () {
                                    userCtrl.text = probeWorkingUser!;
                                    setDialogState(() {});
                                  },
                                  child: Text('Use $probeWorkingUser', style: TextStyle(fontSize: minFont)),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ],
                    if (dialogError != null) ...[
                      const SizedBox(height: 10),
                      Text(dialogError!, style: TextStyle(color: const Color(0xFFFF8B8B), fontSize: minFont)),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(ctx),
                child: Text('Cancel', style: TextStyle(fontSize: minFont)),
              ),
              if (!isMultiUri)
                OutlinedButton.icon(
                  icon: const Icon(Icons.network_check, size: 16),
                  label: Text('Test', style: TextStyle(fontSize: minFont)),
                  onPressed: busy || testing ? null : runProbe,
                ),
              if (!isEdit && !isMultiUri && probeState == 'ok')
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: _signature,
                    foregroundColor: Colors.black87,
                  ),
                  icon: const Icon(Icons.terminal, size: 16),
                  label: Text('Save & Connect', style: TextStyle(fontSize: minFont, fontWeight: FontWeight.w600)),
                  onPressed: busy ? null : () => saveHost(openTerminalAfter: true),
                )
              else
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: _signature,
                    foregroundColor: Colors.black87,
                  ),
                  onPressed: busy ? null : () => saveHost(),
                  child: busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87),
                        )
                      : Text(
                          isEdit
                              ? 'Save Changes'
                              : isMultiUri
                                  ? 'Save ${multiUris.length} Hosts'
                                  : 'Save Host',
                          style: TextStyle(fontSize: minFont, fontWeight: FontWeight.w600),
                        ),
                ),
            ],
          );
        },
      ),
    );
  }

  void _showAddPresetDialog({VaultPreset? existing}) {
    final existingLocal = existing?.forwards.where((f) => f.kind == TunnelKind.local).firstOrNull;
    final existingDynamic = existing?.forwards.where((f) => f.kind == TunnelKind.dynamic).firstOrNull;
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final targetCtrl = TextEditingController(text: existing?.target ?? '');
    final localSpecCtrl = TextEditingController(
      text: existing == null
          ? '8080:localhost:80'
          : (existingLocal != null
              ? '${existingLocal.localPort ?? 8080}:${existingLocal.remoteHost}:${existingLocal.remotePort}'
              : ''),
    );
    final socksCtrl = TextEditingController(
      text: existingDynamic?.localPort?.toString() ?? '',
    );

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E2430),
        title: Text(existing == null ? 'Create Multi-Tunnel Preset' : 'Edit Multi-Tunnel Preset'),
        content: SingleChildScrollView(
          child: SizedBox(
            width: 450,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'Preset Name (e.g. dev-stack)')),
                const SizedBox(height: 12),
                TextField(controller: targetCtrl, decoration: const InputDecoration(labelText: 'Target Host / Alias')),
                const SizedBox(height: 12),
                TextField(
                  controller: localSpecCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Local Forwards (-L)',
                    hintText: 'e.g. 8080:localhost:80',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: socksCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Dynamic SOCKS5 Port (-D)',
                    hintText: 'e.g. 1080 (optional)',
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final name = nameCtrl.text.trim();
              final target = targetCtrl.text.trim();
              if (name.isEmpty || target.isEmpty) return;

              final forwards = <VaultPresetForward>[];
              final lSpec = localSpecCtrl.text.trim();
              if (lSpec.isNotEmpty) {
                final parts = lSpec.split(':');
                if (parts.length >= 2) {
                  forwards.add(VaultPresetForward(
                    kind: TunnelKind.local,
                    localPort: int.tryParse(parts[0]),
                    remoteHost: parts.length == 3 ? parts[1] : 'localhost',
                    remotePort: int.tryParse(parts.length == 3 ? parts[2] : parts[1]) ?? 80,
                  ));
                }
              }

              final sPort = int.tryParse(socksCtrl.text.trim());
              if (sPort != null) {
                forwards.add(VaultPresetForward(
                  kind: TunnelKind.dynamic,
                  localPort: sPort,
                ));
              }

              // Preserve any non-local/non-dynamic forwards (e.g. remote) when editing.
              if (existing != null) {
                forwards.addAll(
                  existing.forwards.where((f) => f.kind != TunnelKind.local && f.kind != TunnelKind.dynamic),
                );
              }

              Navigator.pop(ctx);
              try {
                await widget.client.vaultAddPreset(
                  VaultPreset(name: name, target: target, forwards: forwards),
                );
                if (existing != null && existing.name != name) {
                  await widget.client.vaultRemovePreset(existing.name);
                }
                _load();
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
              }
            },
            child: Text(existing == null ? 'Save Preset' : 'Save Changes'),
          ),
        ],
      ),
    );
  }

  String? _defaultSshConfigPath() {
    if (kIsWeb) return null;
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home == null || home.isEmpty) return null;
    return '$home${Platform.pathSeparator}.ssh${Platform.pathSeparator}config';
  }

  Future<void> _showSshConfigEditorDialog() async {
    final configPath = _desktopScan?.sshConfigPath ?? _defaultSshConfigPath();
    if (configPath == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Local ~/.ssh/config editing is not available on this platform.')),
        );
      }
      return;
    }

    final file = File(configPath);
    String initialText = '';
    try {
      if (await file.exists()) {
        initialText = await file.readAsString();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to read $configPath: $e')),
        );
      }
      return;
    }

    if (!mounted) return;
    final ctrl = TextEditingController(text: initialText);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E2430),
        title: const Row(
          children: [
            Icon(Icons.edit_note, color: Color(0xFF99AEBB), size: 22),
            SizedBox(width: 8),
            Expanded(child: Text('Edit Local SSH Config')),
          ],
        ),
        content: SizedBox(
          width: 640,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                configPath,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white54),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ctrl,
                maxLines: 18,
                minLines: 12,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.white),
                decoration: InputDecoration(
                  filled: true,
                  fillColor: const Color(0xFF12161F),
                  hintText: 'Host my-server\n    HostName 192.168.1.10\n    User ubuntu\n    IdentityFile ~/.ssh/id_ed25519',
                  hintStyle: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.white24),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton.icon(
            icon: const Icon(Icons.save, size: 16),
            label: const Text('Save & Re-scan'),
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await file.parent.create(recursive: true);
                await file.writeAsString(ctrl.text);
                if (!Platform.isWindows) {
                  await Process.run('chmod', ['600', file.path]);
                }
                final scan = await widget.client.importScanDesktop();
                ResultsCacheService.setDesktopScan(scan);
                if (mounted) {
                  setState(() => _desktopScan = scan);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Saved $configPath (${scan.hosts.length} host(s) scanned).')),
                  );
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Failed to save $configPath: $e')),
                  );
                }
              }
            },
          ),
        ],
      ),
    );
  }

  void _showGenerateKeyDialog() {
    String algorithm = 'ed25519';
    final nameCtrl = TextEditingController(text: 'id_ed25519');
    final commentCtrl = TextEditingController(text: 'user@termaxal');
    final passCtrl = TextEditingController();

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xFF1E2430),
          title: const Row(
            children: [
              Icon(Icons.key, color: Colors.cyanAccent, size: 20),
              SizedBox(width: 8),
              Text('Generate Cryptographic SSH Key Pair'),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 480,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Generates a high-security asymmetric key pair and saves it directly to ~/.ssh/ with secure 0600 permissions.',
                    style: TextStyle(fontSize: 12, color: Colors.white70),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    initialValue: algorithm,
                    decoration: const InputDecoration(labelText: 'Key Algorithm'),
                    items: const [
                      DropdownMenuItem(
                        value: 'ed25519',
                        child: Text('Ed25519 (Recommended - High security & fast)'),
                      ),
                      DropdownMenuItem(
                        value: 'rsa',
                        child: Text('RSA (3072-bit legacy compatibility)'),
                      ),
                      DropdownMenuItem(
                        value: 'ecdsa',
                        child: Text('ECDSA (NIST P-256)'),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setDialogState(() {
                          algorithm = val;
                          if (val == 'ed25519') nameCtrl.text = 'id_ed25519';
                          if (val == 'rsa') nameCtrl.text = 'id_rsa';
                          if (val == 'ecdsa') nameCtrl.text = 'id_ecdsa';
                        });
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Key Filename',
                      hintText: 'e.g. id_ed25519 or id_termaxal',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: commentCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Comment / Identifier',
                      hintText: 'e.g. user@hostname',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passCtrl,
                    enableIMEPersonalizedLearning: false,
                    enableSuggestions: false,
                    autocorrect: false,
                    autofillHints: const [],
                    decoration: InputDecoration(
                      labelText: 'Passphrase (Optional)',
                      hintText: 'Leave empty for unencrypted key',
                      suffixIcon: IconButton(
                        tooltip: 'Secure In-App Keypad',
                        icon: const Icon(Icons.dialpad, size: 18, color: Color(0xFF99AEBB)),
                        onPressed: () async {
                          final entered = await showSecureKeypadDialog(
                            ctx,
                            title: 'SSH Key Passphrase',
                            initialValue: passCtrl.text,
                          );
                          if (entered != null) passCtrl.text = entered;
                        },
                      ),
                    ),
                    obscureText: true,
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton.icon(
              icon: const Icon(Icons.security),
              label: const Text('Generate Key Pair'),
              onPressed: () async {
                final name = nameCtrl.text.trim();
                final comment = commentCtrl.text.trim();
                final pass = passCtrl.text;
                Navigator.pop(ctx);

                try {
                  final res = await widget.client.generateKeyPair(
                    algorithm: algorithm,
                    name: name.isEmpty ? null : name,
                    comment: comment.isEmpty ? null : comment,
                    passphrase: pass.isEmpty ? null : pass,
                  );
                  await _load();
                  if (!mounted) return;
                  _showExportKeyDialog(res.key, privateKeyPem: res.privateKeyPem);
                } catch (e) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Failed to generate key pair: $e')),
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _ensureVaultUnlockedForWrite() async {
    if (_status?.unlocked == true) return true;
    if (_status?.initialized == true && _deviceLockAvailable && _deviceLockEnrolled) {
      _authenticatingDeviceLock = true;
      try {
        final pass = await DeviceLockService.unlockWithDeviceLock();
        if (pass != null && pass.isNotEmpty) {
          await widget.client.vaultUnlock(pass);
          await _load();
          return _status?.unlocked == true;
        }
      } catch (_) {
      } finally {
        _authenticatingDeviceLock = false;
      }
    }
    if (!mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _status?.initialized == false
              ? 'Initialize your Vault first to store hosts securely.'
              : 'Unlock your Vault first to store hosts securely.',
        ),
      ),
    );
    if (_status?.initialized == false) {
      _showInitDialog();
    } else {
      _showUnlockDialog();
    }
    return false;
  }

  Future<void> _connectToHost(VaultHost h) async {
    try {
      final screenWidth = MediaQuery.of(context).size.width;
      final screenHeight = MediaQuery.of(context).size.height;
      final cols = (screenWidth / 8.5).floor().clamp(80, 260);
      final rows = (screenHeight / 18.0).floor().clamp(24, 80);
      final connectTarget = h.hostname.isNotEmpty
          ? '${h.user != null && h.user!.isNotEmpty ? '${h.user}@' : ''}${h.hostname}:${h.port}'
          : h.alias;
      final res = await runWithAuthPrompts(
        context,
        client: widget.client,
        host: connectTarget,
        action: (opts) => widget.client.openShell(
          host: connectTarget,
          cols: cols,
          rows: rows,
          identity: opts.identity ?? h.identityFile,
          trustHostKey: opts.trustHostKey,
          keyPassphrase: opts.keyPassphrase,
        ),
      );
      if (res == null || !mounted) return;
      final newId = res['shell_id'] as int? ?? 0;
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => TerminalScreen(
            client: widget.client,
            initialShellId: newId,
            initialHost: h.alias,
          ),
        ),
      );
    } catch (e, st) {
      if (!mounted) return;
      DiagnosticDialog.show(
        context,
        operation: 'Connect to SSH Host (${h.alias})',
        error: e,
        stackTrace: st,
        directions: [
          'Check network routing and verify target server is online: ping ${h.hostname}.',
          'Confirm the SSH identity key exists: ${h.identityFile ?? "default key"}.',
          'Check if port ${h.port} is open and accepting SSH connections.',
        ],
        contextData: {
          'Host Alias': h.alias,
          'Hostname': h.hostname,
          'Port': '${h.port}',
          'User': h.user ?? 'default',
        },
      );
    }
  }

  Future<void> _importAndSaveServerUri(String rawUri, {String source = 'server-string'}) async {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) return;
    final parsedRes = await widget.client.importParse(
      trimmed,
      format: 'uri',
      sourceName: source,
    );
    if (parsedRes.hosts.isEmpty) {
      throw Exception('Could not parse any server details from "$trimmed"');
    }

    if (!await _ensureVaultUnlockedForWrite()) {
      throw Exception('Vault must be unlocked to store imported hosts.');
    }

    // Disambiguate duplicate aliases when multiple interfaces (LAN + VPN) are imported together.
    final usedAliases = <String>{};
    final hostsToSave = <VaultHost>[];
    for (final h in parsedRes.hosts) {
      var alias = h.alias;
      if (usedAliases.contains(alias.toLowerCase())) {
        final isVpnIp = _isCgnatOrTailscaleIp(h.hostname);
        var candidate = isVpnIp ? '$alias-vpn' : '$alias-2';
        int n = 2;
        while (usedAliases.contains(candidate.toLowerCase())) {
          n++;
          candidate = '$alias-$n';
        }
        alias = candidate;
      }
      usedAliases.add(alias.toLowerCase());
      final tags = List<String>.from(h.tags);
      if (_isCgnatOrTailscaleIp(h.hostname) && !tags.contains('tailscale')) {
        tags.add('tailscale');
      }
      hostsToSave.add(VaultHost(
        alias: alias,
        hostname: h.hostname,
        port: h.port,
        user: h.user,
        identityFile: h.identityFile,
        tags: tags,
      ));
    }

    await widget.client.importCommit(
      hosts: hostsToSave,
      toVault: true,
      toSshConfig: false,
    );
    await _load();
    if (!mounted) return;
    final summary = hostsToSave.length == 1
        ? '${hostsToSave.first.alias} (${hostsToSave.first.user ?? ""}@${hostsToSave.first.hostname}:${hostsToSave.first.port})'
        : '${hostsToSave.length} host profiles (${hostsToSave.map((e) => e.hostname).join(", ")})';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Saved $summary directly to Encrypted Vault')),
    );
  }

  static bool _isCgnatOrTailscaleIp(String host) {
    final parts = host.split('.');
    if (parts.length == 4) {
      final a = int.tryParse(parts[0]);
      final b = int.tryParse(parts[1]);
      if (a == 100 && b != null && b >= 64 && b <= 127) return true;
    }
    return host.toLowerCase().startsWith('fd7a:115c:a1e0:');
  }

  List<({String user, String host, int port, String identity, String alias})> _previewSshUris(String raw) {
    final out = <({String user, String host, int port, String identity, String alias})>[];
    for (final rawLine in raw.trim().split('\n')) {
      final line = rawLine.trim();
      if (!line.startsWith('ssh://')) continue;
      try {
        final uri = Uri.parse(line);
        if (uri.host.isEmpty) continue;
        final user = uri.userInfo;
        final port = uri.hasPort ? uri.port : 22;
        final identity = uri.queryParameters['identity'] ??
            uri.queryParameters['key'] ??
            uri.queryParameters['identity_file'] ??
            '';
        final alias = uri.fragment.isNotEmpty ? Uri.decodeComponent(uri.fragment) : uri.host;
        out.add((user: user, host: uri.host, port: port, identity: identity, alias: alias));
      } catch (_) {}
    }
    return out;
  }

  Future<void> _showImportServerStringDialog({String? initialUri}) async {
    final uriCtrl = TextEditingController(text: initialUri ?? '');
    if (uriCtrl.text.isEmpty) {
      try {
        final clip = await Clipboard.getData(Clipboard.kTextPlain);
        final text = clip?.text?.trim() ?? '';
        if (text.contains('ssh://')) {
          final lines = text
              .split(RegExp(r'\s+'))
              .where((t) => t.startsWith('ssh://'))
              .join('\n');
          if (lines.isNotEmpty) uriCtrl.text = lines;
        }
      } catch (_) {}
    }
    if (!mounted) return;

    bool busy = false;
    String? errorMsg;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final previews = _previewSshUris(uriCtrl.text);
          return AlertDialog(
            backgroundColor: const Color(0xFF1E2430),
            title: const Row(
              children: [
                Icon(Icons.link, color: Color(0xFF99AEBB), size: 20),
                SizedBox(width: 8),
                Expanded(child: Text('Import Server String(s) (ssh://)')),
              ],
            ),
            content: SizedBox(
              width: 520,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: uriCtrl,
                      enabled: !busy,
                      maxLines: 4,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                      decoration: InputDecoration(
                        labelText: 'Server String(s) — one per line (LAN + VPN)',
                        hintText: 'ssh://user@192.168.1.50?identity=id_ed25519#my-server\nssh://user@100.64.0.2?identity=id_ed25519#my-server',
                        suffixIcon: IconButton(
                          tooltip: 'Paste from clipboard',
                          icon: const Icon(Icons.paste, size: 18),
                          onPressed: busy
                              ? null
                              : () async {
                                  final clip = await Clipboard.getData(Clipboard.kTextPlain);
                                  if (clip?.text != null) {
                                    final raw = clip!.text!.trim();
                                    final extracted = raw
                                        .split(RegExp(r'\s+'))
                                        .where((t) => t.startsWith('ssh://'))
                                        .join('\n');
                                    uriCtrl.text = extracted.isNotEmpty ? extracted : raw;
                                    setDialogState(() => errorMsg = null);
                                  }
                                },
                        ),
                      ),
                      onChanged: (_) => setDialogState(() => errorMsg = null),
                    ),
                    const SizedBox(height: 12),
                    if (previews.isNotEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF10141D),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFF99AEBB).withValues(alpha: 0.4)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Parsed Server Profile${previews.length == 1 ? "" : "s (${previews.length})"}:',
                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF99AEBB)),
                            ),
                            const SizedBox(height: 6),
                            for (int idx = 0; idx < previews.length; idx++) ...[
                              if (idx > 0) const Divider(height: 12, color: Colors.white12),
                              Text(
                                '${previews[idx].alias}${_isCgnatOrTailscaleIp(previews[idx].host) ? " [VPN]" : ""}',
                                style: const TextStyle(fontFamily: 'monospace', fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white),
                              ),
                              Text(
                                '${previews[idx].user.isEmpty ? "(default)" : previews[idx].user}@${previews[idx].host}:${previews[idx].port}'
                                '${previews[idx].identity.isNotEmpty ? "  •  key: ${previews[idx].identity}" : ""}',
                                style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.cyanAccent),
                              ),
                            ],
                          ],
                        ),
                      ),
                    if (errorMsg != null) ...[
                      const SizedBox(height: 10),
                      Text(errorMsg!, style: const TextStyle(color: Color(0xFFFF8B8B), fontSize: 12)),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton.icon(
                icon: busy
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.save_alt, size: 16),
                label: Text(previews.length > 1 ? 'Save ${previews.length} Profiles' : 'Save Local Copy'),
                onPressed: busy || previews.isEmpty
                    ? null
                    : () async {
                        setDialogState(() {
                          busy = true;
                          errorMsg = null;
                        });
                        try {
                          await _importAndSaveServerUri(uriCtrl.text);
                          if (ctx.mounted) Navigator.pop(ctx);
                        } catch (e) {
                          if (ctx.mounted) {
                            setDialogState(() {
                              busy = false;
                              errorMsg = '$e';
                            });
                          }
                        }
                      },
              ),
            ],
          );
        },
      ),
    );
  }

  void _showExportKeyDialog(SshKeyInfo key, {String? privateKeyPem}) {
    final pubKey = key.publicKey;
    final targetCtrl = TextEditingController(text: 'user@remote-host');
    final aliasCtrl = TextEditingController();
    String selectedFormat = 'host-sh';

    ({String user, String host, int port, String alias}) parseTarget() {
      var raw = targetCtrl.text.trim();
      if (raw.isEmpty) raw = 'user@remote-host';
      var user = 'user';
      var hostPort = raw;
      final at = raw.lastIndexOf('@');
      if (at >= 0) {
        user = raw.substring(0, at).trim();
        if (user.isEmpty) user = 'user';
        hostPort = raw.substring(at + 1).trim();
      }
      var host = hostPort;
      var port = 22;
      final colon = hostPort.lastIndexOf(':');
      if (colon > 0 && !hostPort.contains(']')) {
        final p = int.tryParse(hostPort.substring(colon + 1));
        if (p != null && p > 0) {
          host = hostPort.substring(0, colon);
          port = p;
        }
      }
      if (host.isEmpty) host = 'remote-host';
      final customAlias = aliasCtrl.text.trim();
      final alias = customAlias.isNotEmpty ? customAlias : host;
      return (user: user, host: host, port: port, alias: alias);
    }

    String buildImportUri(({String user, String host, int port, String alias}) t) {
      final portPart = t.port == 22 ? '' : ':${t.port}';
      final idEncoded = Uri.encodeComponent(key.path.isNotEmpty ? key.path : key.name);
      final aliasEncoded = Uri.encodeComponent(t.alias);
      return 'ssh://${t.user}@${t.host}$portPart?identity=$idEncoded#$aliasEncoded';
    }

    String formatPayload(String fmt) {
      final t = parseTarget();
      final userHost = '${t.user}@${t.host}';
      final portFlag = t.port == 22 ? '' : ' -p ${t.port}';
      final hostSpec = t.port == 22 ? userHost : '$userHost:${t.port}';
      final pubPathDisplay = key.pubPath ?? '~/.ssh/${key.name}.pub';
      final escapedPub = pubKey.replaceAll("'", "'\\''");
      final pubParts = pubKey.trim().split(RegExp(r'\s+'));
      final keyBlob = pubParts.length >= 2 ? '${pubParts[0]} ${pubParts[1]}' : pubKey.trim();
      final idQuery = Uri.encodeComponent(key.name);

      switch (fmt) {
        case 'host-sh':
          return _buildHostShOneLiner(key, port: t.port);
        case 'host-ps':
          final psPub = pubKey.replaceAll("'", "''");
          final psBlob = keyBlob.replaceAll("'", "''");
          return "\$d=\"\$env:USERPROFILE\\.ssh\"; \$ak=\"\$d\\authorized_keys\"; "
              "if (!(Test-Path \$d)) { New-Item -ItemType Directory -Path \$d | Out-Null }; "
              "if (!(Test-Path \$ak) -or !(Select-String -Path \$ak -SimpleMatch -Quiet '$psBlob')) { Add-Content -Path \$ak -Value '$psPub' }; "
              "Get-NetIPAddress -AddressFamily IPv4 | Where-Object { \$_.IPAddress -ne '127.0.0.1' -and \$_.IPAddress -notlike '169.254.*' } | ForEach-Object { \"ssh://\$env:USERNAME@\$(\$_.IPAddress)${t.port == 22 ? '' : ':${t.port}'}?identity=$idQuery#\$env:COMPUTERNAME\" }";
        case 'ssh-copy-id':
          return 'ssh-copy-id$portFlag -i $pubPathDisplay $userHost';
        case 'termaxal':
          return 'termaxal key setup -i ${key.name} $hostSpec';
        case 'ssh-pipe':
          final escapedBlob = keyBlob.replaceAll("'", "'\\''");
          return "printf '%s\\n' '$escapedPub' | ssh$portFlag $userHost 'umask 077; mkdir -p ~/.ssh && touch ~/.ssh/authorized_keys && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys && K=\$(cat) && grep -qF \"$escapedBlob\" ~/.ssh/authorized_keys || printf \"%s\\n\" \"\$K\" >> ~/.ssh/authorized_keys'";
        case 'powershell':
          final psPub = pubKey.replaceAll('"', '`"');
          return 'ssh$portFlag $userHost "powershell -Command \\"New-Item -Force -ItemType Directory \\\$env:USERPROFILE\\\\.ssh | Out-Null; Add-Content -Path \\\$env:USERPROFILE\\\\.ssh\\\\authorized_keys -Value \'$psPub\'\\""';
        case 'cloud-init':
          return 'ssh_authorized_keys:\n  - $pubKey';
        case 'json':
          return const JsonEncoder.withIndent('  ').convert({
            'name': key.name,
            'algorithm': key.algorithm,
            'fingerprint': key.fingerprint,
            'comment': key.comment,
            'public_key': pubKey,
            'import_uri': buildImportUri(t),
          });
        case 'authorized_keys':
        default:
          return pubKey;
      }
    }

    const hostFormats = <(String, String)>[
      ('host-sh', 'Host Shell (Linux/macOS)'),
      ('host-ps', 'Host PowerShell (Win)'),
    ];
    const clientFormats = <(String, String)>[
      ('ssh-copy-id', 'Client: ssh-copy-id'),
      ('termaxal', 'Client: termaxal CLI'),
      ('ssh-pipe', 'Client: SSH Pipe'),
      ('powershell', 'Client: SSH PowerShell'),
    ];
    const otherFormats = <(String, String)>[
      ('authorized_keys', 'authorized_keys'),
      ('cloud-init', 'Cloud-init YAML'),
      ('json', 'JSON'),
    ];

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final parsed = parseTarget();
          final importUri = buildImportUri(parsed);
          final payload = formatPayload(selectedFormat);
          return AlertDialog(
            backgroundColor: const Color(0xFF1E2430),
            title: Row(
              children: [
                const Icon(Icons.share, color: Colors.tealAccent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Export Key: ${key.name}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: SizedBox(
                width: 580,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: Colors.cyanAccent.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            key.algorithm,
                            style: const TextStyle(
                              color: Colors.cyanAccent,
                              fontWeight: FontWeight.bold,
                              fontSize: 11,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Fingerprint: ${key.fingerprint}',
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: targetCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Target ([user@]host[:port])',
                              hintText: 'user@hostname',
                              isDense: true,
                              prefixIcon: Icon(Icons.dns_outlined, size: 16),
                            ),
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                            onChanged: (_) => setDialogState(() {}),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: aliasCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Alias (optional)',
                              hintText: 'prod-box',
                              isDense: true,
                            ),
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                            onChanged: (_) => setDialogState(() {}),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      'Run on Host (Server) — installs key & prints import string:',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Colors.white),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final (id, label) in hostFormats)
                          ChoiceChip(
                            label: Text(label, style: const TextStyle(fontSize: 11)),
                            selected: selectedFormat == id,
                            selectedColor: const Color(0xFF99AEBB).withValues(alpha: 0.3),
                            onSelected: (_) => setDialogState(() => selectedFormat = id),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Run from Client / Other Formats:',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Colors.white),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final (id, label) in [...clientFormats, ...otherFormats])
                          ChoiceChip(
                            label: Text(label, style: const TextStyle(fontSize: 11)),
                            selected: selectedFormat == id,
                            selectedColor: const Color(0xFF99AEBB).withValues(alpha: 0.3),
                            onSelected: (_) => setDialogState(() => selectedFormat = id),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10141D),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.blueGrey.shade800),
                      ),
                      child: SelectableText(
                        payload,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Importable Termaxal Server String:',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF99AEBB)),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10141D),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFF99AEBB).withValues(alpha: 0.4)),
                      ),
                      child: SelectableText(
                        importUri,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.cyanAccent),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('Copy Command / Format'),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: payload));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Copied to clipboard')),
                            );
                          },
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.link, size: 16),
                          label: const Text('Copy Import String'),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: importUri));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Importable server string copied')),
                            );
                          },
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.paste, size: 16),
                          label: const Text('Paste Server Output (ssh://)'),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _showImportServerStringDialog();
                          },
                        ),
                        FilledButton.tonalIcon(
                          icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                          label: const Text('Record Server in Termaxal'),
                          onPressed: () async {
                            try {
                              await _importAndSaveServerUri(importUri, source: 'key-export');
                            } catch (e) {
                              if (!mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text('Failed to record server: $e')),
                              );
                            }
                          },
                        ),
                        FilledButton.tonalIcon(
                          icon: const Icon(Icons.upload_outlined, size: 16),
                          label: const Text('Install Directly on Server'),
                          onPressed: () async {
                            final host = targetCtrl.text.trim();
                            Navigator.pop(ctx);
                            final res = await showSetupKeyDialog(
                              context,
                              client: widget.client,
                              initialHost: host == 'user@remote-host' ? null : host,
                              initialKeyNameOrPath: key.path,
                            );
                            if (res != null && mounted) {
                              _load();
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    res.alreadyInstalled
                                        ? '${res.keyName} is already authorized on ${res.user}@${res.host}'
                                        : 'Installed ${res.keyName} on ${res.user}@${res.host}',
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.save_alt, size: 16),
                          label: const Text('Save .pub File'),
                          onPressed: () => saveReportToFile(
                            context,
                            '${key.name}.pub',
                            '$pubKey\n',
                          ),
                        ),
                        if (privateKeyPem != null && privateKeyPem.isNotEmpty)
                          OutlinedButton.icon(
                            icon: const Icon(Icons.vpn_key_outlined, size: 16),
                            label: const Text('Save Private Keyfile'),
                            onPressed: () => saveReportToFile(
                              context,
                              key.name,
                              privateKeyPem,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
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

  void _showKeyAlertNotice(SshKeyInfo k) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E2430),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.amberAccent),
            SizedBox(width: 8),
            Text('Security Standard Notice'),
          ],
        ),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.3)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.lock_open, color: Colors.amberAccent, size: 28),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Unencrypted Key: ${k.name}', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.amberAccent)),
                          const SizedBox(height: 4),
                          const Text(
                            'This private key is stored on disk without passphrase encryption (encryption-free). Anyone with file access to this device can authenticate as you.',
                            style: TextStyle(fontSize: 12, color: Colors.white70),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (k.warnings.isNotEmpty) ...[
                const Text('Standards & Hygiene Findings:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                const SizedBox(height: 6),
                ...k.warnings.map((w) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('• ', style: TextStyle(color: Colors.amberAccent)),
                      Expanded(child: Text(w, style: const TextStyle(fontSize: 12, color: Colors.white70))),
                    ],
                  ),
                )),
                const SizedBox(height: 12),
              ],
              const Text('Recommended Remediation:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFF10141D),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: SelectableText(
                  'ssh-keygen -p -f "${k.path}"',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.cyanAccent),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              await SecurityAlertsService.dismiss('key:${k.name}');
              setState(() {});
            },
            child: const Text('Dismiss for this key', style: TextStyle(color: Colors.white60)),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              await SecurityAlertsService.setEnabled(false);
              setState(() {});
            },
            child: const Text('Permanently turn off all alert icons', style: TextStyle(color: Colors.amberAccent)),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _buildKeysTab() {
    final isCompact = MediaQuery.of(context).size.width < 720;
    final headerActions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          icon: Icon(
            SecurityAlertsService.isEnabled ? Icons.shield : Icons.shield_outlined,
            size: 16,
            color: SecurityAlertsService.isEnabled ? Colors.tealAccent : Colors.white38,
          ),
          label: Text(
            SecurityAlertsService.isEnabled ? 'Standards Alerts: ON' : 'Standards Alerts: OFF',
            style: TextStyle(
              fontSize: 12,
              color: SecurityAlertsService.isEnabled ? Colors.tealAccent : Colors.white38,
            ),
          ),
          onPressed: () async {
            await SecurityAlertsService.setEnabled(!SecurityAlertsService.isEnabled);
            setState(() {});
          },
        ),
        FilledButton.icon(
          icon: const Icon(Icons.add),
          label: const Text('Generate Key Pair'),
          style: FilledButton.styleFrom(
            backgroundColor: Colors.tealAccent.shade700,
            foregroundColor: Colors.black,
          ),
          onPressed: _showGenerateKeyDialog,
        ),
      ],
    );

    return Padding(
      padding: EdgeInsets.all(isCompact ? 12.0 : 16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isCompact) ...[
            const Text(
              'SSH Key Pairs & Distribution',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
            ),
            const SizedBox(height: 4),
            const Text(
              'Cryptographic key pairs in ~/.ssh/ ready for authentication and server distribution.',
              style: TextStyle(fontSize: 12, color: Colors.white60),
            ),
            const SizedBox(height: 10),
            headerActions,
          ] else
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'SSH Key Pairs & Distribution',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                      ),
                      SizedBox(height: 4),
                      Text(
                        'Cryptographic key pairs in ~/.ssh/ ready for authentication and server distribution.',
                        style: TextStyle(fontSize: 12, color: Colors.white60),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                headerActions,
              ],
            ),
          const SizedBox(height: 16),
          Expanded(
            child: _keys.isEmpty
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.vpn_key_outlined, size: 56, color: Colors.blueGrey.shade700),
                          const SizedBox(height: 16),
                          const Text('No SSH Keys Found in ~/.ssh/', style: TextStyle(fontSize: 16, color: Colors.white70)),
                          const SizedBox(height: 8),
                          const Text(
                            'Generate an Ed25519 key pair with high performance and strong elliptic-curve security to log into remote servers without passwords.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white38, fontSize: 12),
                          ),
                          const SizedBox(height: 20),
                          FilledButton.icon(
                            icon: const Icon(Icons.add),
                            label: const Text('Generate Ed25519 Key Pair'),
                            onPressed: _showGenerateKeyDialog,
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: _keys.length,
                    itemBuilder: (ctx, i) {
                      final k = _keys[i];
                      final protectedByVaultOrDevice = _status?.initialized == true || _deviceLockEnrolled;
                      final nonEncryptionWarnings = k.warnings
                          .where((w) => !w.toLowerCase().contains('without a passphrase'))
                          .toList();
                      final isUnencrypted = !protectedByVaultOrDevice && (k.isUnencrypted || !k.hasPassphrase);
                      final isAlertActive = SecurityAlertsService.isAlertActive(
                        'key:${k.name}',
                        isUnencrypted || nonEncryptionWarnings.isNotEmpty,
                      );

                      final keyActions = <Widget>[
                        OutlinedButton.icon(
                          icon: const Icon(Icons.upload_outlined, size: 16),
                          label: const Text('Install on Host'),
                          onPressed: () async {
                            final res = await showSetupKeyDialog(
                              context,
                              client: widget.client,
                              initialKeyNameOrPath: k.path,
                            );
                            if (res != null && mounted) {
                              _load();
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    res.alreadyInstalled
                                        ? '${res.keyName} is already authorized on ${res.user}@${res.host}'
                                        : 'Installed ${res.keyName} on ${res.user}@${res.host}',
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                        FilledButton.tonalIcon(
                          icon: const Icon(Icons.share, size: 16),
                          label: const Text('Export Public Key'),
                          onPressed: () => _showExportKeyDialog(k),
                        ),
                      ];

                      return Card(
                        color: const Color(0xFF161B26),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(color: Colors.blueGrey.shade900),
                        ),
                        margin: const EdgeInsets.only(bottom: 12),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: Colors.tealAccent.withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Icon(Icons.key, color: Colors.tealAccent, size: 20),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Wrap(
                                          spacing: 8,
                                          runSpacing: 6,
                                          crossAxisAlignment: WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              k.name,
                                              style: const TextStyle(
                                                fontSize: 16,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.white,
                                              ),
                                            ),
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: Colors.cyanAccent.withValues(alpha: 0.2),
                                                borderRadius: BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                k.algorithm,
                                                style: const TextStyle(fontSize: 10, color: Colors.cyanAccent, fontWeight: FontWeight.bold),
                                              ),
                                            ),
                                            if (isAlertActive)
                                              InkWell(
                                                onTap: () => _showKeyAlertNotice(k),
                                                borderRadius: BorderRadius.circular(4),
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: Colors.amber.withValues(alpha: 0.15),
                                                    borderRadius: BorderRadius.circular(4),
                                                    border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.4)),
                                                  ),
                                                  child: const Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Icon(Icons.warning_amber_rounded, size: 14, color: Colors.amberAccent),
                                                      SizedBox(width: 4),
                                                      Text(
                                                        'UNENCRYPTED',
                                                        style: TextStyle(fontSize: 10, color: Colors.amberAccent, fontWeight: FontWeight.bold),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              )
                                            else if (k.hasPassphrase && !k.isUnencrypted)
                                              const Tooltip(
                                                message: 'Passphrase Protected (Encrypted)',
                                                child: Icon(Icons.lock, size: 14, color: Color(0xFF99AEBB)),
                                              )
                                            else if (protectedByVaultOrDevice)
                                              Tooltip(
                                                message: _deviceLockEnrolled
                                                    ? 'Protected by Device Lock & Vault Master Passphrase (no separate per-key passphrase)'
                                                    : 'Protected by Vault Master Passphrase (no separate per-key passphrase)',
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0xFF99AEBB).withValues(alpha: 0.15),
                                                    borderRadius: BorderRadius.circular(4),
                                                  ),
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        _deviceLockEnrolled ? Icons.fingerprint : Icons.shield_outlined,
                                                        size: 13,
                                                        color: const Color(0xFF99AEBB),
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Text(
                                                        _deviceLockEnrolled ? 'DEVICE LOCK' : 'VAULT PROTECTED',
                                                        style: const TextStyle(
                                                          fontSize: 10,
                                                          color: Color(0xFF99AEBB),
                                                          fontWeight: FontWeight.bold,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          k.path,
                                          style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white54),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (!isCompact) ...[
                                    const SizedBox(width: 8),
                                    keyActions[0],
                                    const SizedBox(width: 8),
                                    keyActions[1],
                                  ],
                                ],
                              ),
                              if (isCompact) ...[
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: keyActions,
                                ),
                              ],
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF10141D),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'Fingerprint: ${k.fingerprint}  •  Comment: ${k.comment.isEmpty ? "none" : k.comment}',
                                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildProtectedTab({
    required bool isUnlocked,
    required Widget child,
    required String unlockedDescription,
  }) {
    if (isUnlocked) return child;
    final s = _status;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                s?.initialized == false ? Icons.shield_outlined : Icons.lock,
                size: 56,
                color: s?.initialized == false ? Colors.blueGrey : Colors.amberAccent,
              ),
              const SizedBox(height: 16),
              Text(
                s?.initialized == false ? 'Vault Not Initialized' : 'Vault is Locked',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white70),
              ),
              const SizedBox(height: 8),
              Text(
                s?.initialized == false
                    ? 'Initialize your encrypted configuration vault to protect hosts and presets.'
                    : 'Unlock the vault with your master passphrase to access and edit these configurations.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white38, fontSize: 12),
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                icon: Icon(s?.initialized == false ? Icons.add_moderator : Icons.lock_open),
                label: Text(s?.initialized == false ? 'Initialize Vault' : 'Unlock Vault'),
                onPressed: s?.initialized == false ? _showInitDialog : _unlockVault,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final s = _status;
    final d = _data;

    return Scaffold(
      backgroundColor: const Color(0xFF0F131A),
      appBar: AppBar(
        title: const Text('E2EE Configuration Vault & SSH Keys'),
        backgroundColor: const Color(0xFF161B22),
        elevation: 0,
        actions: [
          if (s != null && s.initialized && s.unlocked)
            TextButton.icon(
              icon: const Icon(Icons.lock, color: Colors.orangeAccent),
              label: const Text('Lock Vault', style: TextStyle(color: Colors.orangeAccent)),
              onPressed: _lock,
            )
          else if (s != null && s.initialized && !s.unlocked)
            FilledButton.icon(
              icon: const Icon(Icons.lock_open),
              label: const Text('Unlock Vault'),
              onPressed: _unlockVault,
            )
          else if (s != null && !s.initialized)
            FilledButton.icon(
              icon: const Icon(Icons.add_moderator),
              label: const Text('Initialize Vault'),
              onPressed: _showInitDialog,
            ),
          IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
          const SizedBox(width: 16),
        ],
        bottom: TabBar(
          controller: _tabController,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          indicatorColor: _signature,
          tabs: [
            Tab(text: 'SSH Keys (${_keys.length})'),
            Tab(text: 'Hosts (${(d?.hosts.length ?? 0) + _ephemeralLocalHosts(d?.hosts ?? const <VaultHost>[]).length})'),
            Tab(text: 'Presets (${d?.presets.length ?? 0})'),
            Tab(text: 'Credentials (${d?.credentials.length ?? 0})'),
            const Tab(text: 'Remote Sync'),
          ],
        ),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text('Error: $_error'))
              : Column(
                  children: [
                    if (_posture.hasWarnings && !_postureDismissed)
                      _buildPostureBanner(),
                    Expanded(
                      child: TabBarView(
                        controller: _tabController,
                        children: [
                    // Tab 0: SSH Keys (Always accessible)
                    _buildKeysTab(),
                    // Tab 1: Hosts (Discovered Linux SSH config hosts + Vault hosts)
                    _buildHostsTab(d?.hosts ?? [], isUnlocked: s?.unlocked == true),
                    // Tab 2: Presets
                    _buildProtectedTab(
                      isUnlocked: s?.unlocked == true,
                      child: _buildPresetsTab(d?.presets ?? []),
                      unlockedDescription: 'Manage multi-port forward and SOCKS5 presets.',
                    ),
                    // Tab 3: Credentials
                    _buildProtectedTab(
                      isUnlocked: s?.unlocked == true,
                      child: _buildCredentialsTab(d?.credentials ?? {}),
                      unlockedDescription: 'Store encrypted credentials and API tokens.',
                    ),
                    // Tab 4: Remote Sync
                    _buildSyncTab(),
                  ],
                ),
              ),
            ],
          ),
    );
  }

  Widget _buildPostureBanner() {
    final issues = <String>[];
    if (_posture.thirdPartyIme != null) {
      issues.add('3rd-party keyboard (${_posture.thirdPartyIme}) — use the Secure Keypad for passphrases');
    }
    if (_posture.accessibilityServices.isNotEmpty) {
      issues.add('Active Accessibility services (${_posture.accessibilityServices.join(', ')})');
    }
    if (_posture.adbEnabled) {
      issues.add('USB/ADB debugging enabled');
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: const BoxDecoration(
        color: Color(0xFF2B2318),
        border: Border(bottom: BorderSide(color: Color(0xFF99AEBB), width: 0.5)),
      ),
      child: Row(
        children: [
          const Icon(Icons.shield_outlined, size: 18, color: Colors.amberAccent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Device posture notice: ${issues.join(' • ')}',
              style: const TextStyle(fontSize: 12, color: Colors.amberAccent),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss',
            icon: const Icon(Icons.close, size: 16, color: Colors.white60),
            onPressed: () => setState(() => _postureDismissed = true),
          ),
        ],
      ),
    );
  }

  bool _isHostInVault(VaultHost local, List<VaultHost> vaultHosts) {
    final localAlias = local.alias.trim().toLowerCase();
    final localHost = local.hostname.trim().toLowerCase();
    final localUser = (local.user ?? '').trim().toLowerCase();
    return vaultHosts.any((vh) {
      if (vh.alias.trim().toLowerCase() == localAlias) return true;
      return vh.hostname.trim().toLowerCase() == localHost &&
          vh.port == local.port &&
          (vh.user ?? '').trim().toLowerCase() == localUser;
    });
  }

  List<VaultHost> _ephemeralLocalHosts(List<VaultHost> vaultHosts) {
    final raw = _desktopScan?.hosts ?? const <VaultHost>[];
    if (vaultHosts.isEmpty) return raw;
    return raw.where((h) => !_isHostInVault(h, vaultHosts)).toList();
  }

  Widget _buildHostsTab(List<VaultHost> hosts, {required bool isUnlocked}) {
    final rawDiscovered = _desktopScan?.hosts ?? const <VaultHost>[];
    final discovered = _ephemeralLocalHosts(hosts);
    final vaultInitialized = _status?.initialized != false;
    final width = MediaQuery.of(context).size.width;
    final isCompact = width < 720;
    final isDesktop = width >= 1024;
    final minFont = isDesktop ? 14.0 : 12.0;

    List<Widget> buildQuickHostActions(VaultHost h, {bool includeImport = false}) {
      final target = _hostTarget(h);
      return <Widget>[
        FilledButton.tonalIcon(
          style: FilledButton.styleFrom(
            backgroundColor: _signature.withValues(alpha: 0.2),
            foregroundColor: Colors.white,
          ),
          icon: const Icon(Icons.terminal, size: 16),
          label: Text('Terminal', style: TextStyle(fontSize: minFont)),
          onPressed: () => _openHostTerminal(h),
        ),
        if (widget.onOpenHostSftp != null)
          OutlinedButton.icon(
            icon: const Icon(Icons.folder_outlined, size: 16, color: _signature),
            label: Text('SFTP', style: TextStyle(fontSize: minFont)),
            onPressed: () => widget.onOpenHostSftp!(target),
          ),
        if (widget.onOpenHostTunnels != null)
          OutlinedButton.icon(
            icon: const Icon(Icons.hub_outlined, size: 16, color: _signature),
            label: Text('Tunnels', style: TextStyle(fontSize: minFont)),
            onPressed: () => widget.onOpenHostTunnels!(target),
          ),
        if (includeImport)
          OutlinedButton.icon(
            icon: const Icon(Icons.save_alt, size: 16),
            label: Text('Import', style: TextStyle(fontSize: minFont)),
            onPressed: () async {
              if (!await _ensureVaultUnlockedForWrite()) return;
              try {
                await widget.client.vaultAddHost(h);
                _load();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Imported "${h.alias}" into Vault.')),
                  );
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Failed to import: $e')),
                  );
                }
              }
            },
          ),
      ];
    }

    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: _signature,
        foregroundColor: Colors.black87,
        icon: const Icon(Icons.add),
        label: Text('Add Host', style: TextStyle(fontSize: minFont, fontWeight: FontWeight.w600)),
        onPressed: _showAddHostDialog,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 88),
        children: [
          // Section 1: Encrypted Vault Saved Hosts (Primary persistent storage)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.lock, size: 18, color: _signature),
                  const SizedBox(width: 8),
                  Text(
                    'Vault Hosts (${hosts.length})',
                    style: TextStyle(fontSize: isDesktop ? 16 : 15, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.add, size: 16, color: _signature),
                    label: Text('Add Host', style: TextStyle(fontSize: minFont)),
                    onPressed: _showAddHostDialog,
                  ),
                  if (!isUnlocked)
                    TextButton.icon(
                      icon: Icon(vaultInitialized ? Icons.lock_open : Icons.add_moderator, size: 16),
                      label: Text(
                        vaultInitialized ? 'Unlock Vault' : 'Initialize Vault',
                        style: TextStyle(fontSize: minFont, color: Colors.amberAccent),
                      ),
                      onPressed: vaultInitialized ? _unlockVault : _showInitDialog,
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (!isUnlocked)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF161B26),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.lock_outline, color: Colors.amberAccent, size: 20),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      vaultInitialized ? 'Vault is locked' : 'Vault not initialized',
                      style: TextStyle(fontSize: minFont, color: Colors.white70),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: vaultInitialized ? _unlockVault : _showInitDialog,
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.amberAccent),
                    child: Text(vaultInitialized ? 'Unlock' : 'Initialize', style: TextStyle(fontSize: minFont)),
                  ),
                ],
              ),
            )
          else if (hosts.isEmpty)
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: const Color(0xFF161B26),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: _signature.withValues(alpha: 0.2)),
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('No saved hosts yet', style: TextStyle(fontSize: minFont, color: Colors.white54)),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: _signature,
                        foregroundColor: Colors.black87,
                      ),
                      icon: const Icon(Icons.add, size: 18),
                      label: Text('Add Host', style: TextStyle(fontSize: minFont, fontWeight: FontWeight.w600)),
                      onPressed: _showAddHostDialog,
                    ),
                  ],
                ),
              ),
            )
          else
            ...hosts.map((h) {
              final quickActions = buildQuickHostActions(h);
              return Card(
                color: const Color(0xFF161B26),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: _signature.withValues(alpha: 0.28)),
                ),
                margin: const EdgeInsets.only(bottom: 12),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _openHostTerminal(h),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: _signature.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.dns, color: _signature, size: 20),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    h.alias,
                                    style: TextStyle(
                                      fontSize: isDesktop ? 15 : 14,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${h.user != null ? '${h.user}@' : ''}${h.hostname}:${h.port}${h.identityFile != null ? '  •  ${h.identityFile}' : ''}',
                                    style: TextStyle(fontFamily: 'monospace', fontSize: minFont, color: Colors.white70),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  if (h.tags.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      children: h.tags
                                          .map((t) => Chip(
                                                label: Text(t, style: TextStyle(fontSize: minFont)),
                                                padding: EdgeInsets.zero,
                                                visualDensity: VisualDensity.compact,
                                                backgroundColor: Colors.white10,
                                              ))
                                          .toList(),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (!isCompact) ...[
                              const SizedBox(width: 8),
                              Wrap(spacing: 6, runSpacing: 6, children: quickActions),
                              const SizedBox(width: 4),
                            ],
                            IconButton(
                              icon: const Icon(Icons.edit_outlined, color: Colors.white70),
                              tooltip: 'Edit Host',
                              onPressed: () => _showAddHostDialog(existing: h),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                              tooltip: 'Delete Host',
                              onPressed: () async {
                                await widget.client.vaultRemoveHost(h.alias);
                                _load();
                              },
                            ),
                          ],
                        ),
                        if (isCompact) ...[
                          const SizedBox(height: 10),
                          Wrap(spacing: 8, runSpacing: 8, children: quickActions),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            }),

          const Divider(height: 28, color: Colors.white12),

          // Section 2: Ephemeral Local SSH Scan (~/.ssh/config)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.terminal, size: 18, color: _signature),
                  const SizedBox(width: 8),
                  Text(
                    'Local SSH Config (${discovered.length})',
                    style: TextStyle(fontSize: isDesktop ? 16 : 15, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                ],
              ),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  if (!kIsWeb)
                    TextButton.icon(
                      icon: const Icon(Icons.edit_note, size: 16),
                      label: Text('Edit ~/.ssh/config', style: TextStyle(fontSize: minFont)),
                      onPressed: _showSshConfigEditorDialog,
                    ),
                  TextButton.icon(
                    icon: const Icon(Icons.sync, size: 16),
                    label: Text('Re-scan', style: TextStyle(fontSize: minFont)),
                    onPressed: () async {
                      try {
                        final scan = await widget.client.importScanDesktop();
                        ResultsCacheService.setDesktopScan(scan);
                        setState(() => _desktopScan = scan);
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Scanned ~/.ssh/config: found ${scan.hosts.length} host(s).')),
                          );
                        }
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Failed to scan ~/.ssh/config: $e')),
                          );
                        }
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (discovered.isEmpty)
            Container(
              padding: const EdgeInsets.all(16),
              margin: const EdgeInsets.only(bottom: 16),
              decoration: BoxDecoration(
                color: const Color(0xFF161B26),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white10),
              ),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 18, color: Colors.white38),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      rawDiscovered.isEmpty
                          ? 'No ~/.ssh/config hosts found'
                          : 'All ${rawDiscovered.length} ~/.ssh/config host(s) are in Vault',
                      style: TextStyle(fontSize: minFont, color: Colors.white54),
                    ),
                  ),
                ],
              ),
            )
          else
            ...discovered.map((h) {
              final hostActions = buildQuickHostActions(h, includeImport: true);

              return Card(
                color: const Color(0xFF161B26),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: _signature.withValues(alpha: 0.3)),
                ),
                margin: const EdgeInsets.only(bottom: 10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _openHostTerminal(h),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: _signature.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.dns, color: _signature, size: 18),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        h.alias,
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: isDesktop ? 15 : 14,
                                          color: Colors.white,
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.white10,
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                        child: Text('~/.ssh/config', style: TextStyle(fontSize: minFont, color: Colors.white70)),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${h.user != null ? '${h.user}@' : ''}${h.hostname}:${h.port}${h.identityFile != null ? '  •  ${h.identityFile}' : ''}',
                                    style: TextStyle(fontFamily: 'monospace', fontSize: minFont, color: Colors.white60),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            if (!isCompact) ...[
                              const SizedBox(width: 8),
                              Wrap(spacing: 6, runSpacing: 6, children: hostActions),
                            ],
                          ],
                        ),
                        if (isCompact) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: hostActions,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }

  Widget _buildPresetsTab(List<VaultPreset> presets) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: Colors.tealAccent.shade700,
        icon: const Icon(Icons.add),
        label: const Text('Add Preset'),
        onPressed: _showAddPresetDialog,
      ),
      body: presets.isEmpty
          ? const Center(child: Text('No saved presets.', style: TextStyle(color: Colors.white38)))
          : ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: presets.length,
              itemBuilder: (ctx, i) {
                final p = presets[i];
                return Card(
                  color: const Color(0xFF161B26),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: Colors.blueGrey.shade900)),
                  margin: const EdgeInsets.only(bottom: 12),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(p.name, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
                                  const Icon(Icons.arrow_forward, size: 14, color: Colors.white38),
                                  Text(p.target, style: const TextStyle(fontSize: 15, color: Colors.cyanAccent)),
                                ],
                              ),
                            ),
                            if (MediaQuery.of(context).size.width >= 720) ...[
                              const SizedBox(width: 8),
                              FilledButton.icon(
                                style: FilledButton.styleFrom(backgroundColor: Colors.teal.shade700),
                                icon: const Icon(Icons.play_arrow, size: 18),
                                label: const Text('Apply Preset'),
                                onPressed: () => _applyPreset(p.name),
                              ),
                              const SizedBox(width: 8),
                            ],
                            IconButton(
                              icon: const Icon(Icons.edit_outlined, color: Colors.white70),
                              tooltip: 'Edit Preset',
                              onPressed: () => _showAddPresetDialog(existing: p),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                              tooltip: 'Delete Preset',
                              onPressed: () async {
                                await widget.client.vaultRemovePreset(p.name);
                                _load();
                              },
                            ),
                          ],
                        ),
                        if (MediaQuery.of(context).size.width < 720) ...[
                          const SizedBox(height: 8),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(backgroundColor: Colors.teal.shade700),
                            icon: const Icon(Icons.play_arrow, size: 18),
                            label: const Text('Apply Preset'),
                            onPressed: () => _applyPreset(p.name),
                          ),
                        ],
                        const Divider(color: Colors.white10),
                        ...p.forwards.map(
                          (f) => Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                const Icon(Icons.check_circle_outline, size: 14, color: Colors.tealAccent),
                                const SizedBox(width: 8),
                                Text(f.display, style: const TextStyle(fontFamily: 'monospace', fontSize: 13, color: Colors.white70)),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildCredentialsTab(Map<String, String> credentials) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: credentials.entries.map((e) {
        return Card(
          color: const Color(0xFF161B26),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: Colors.blueGrey.shade900)),
          margin: const EdgeInsets.only(bottom: 8),
          child: ListTile(
            leading: const Icon(Icons.key, color: Colors.amberAccent),
            title: Text(e.key, style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: const Text('•••••••••••••••• (Encrypted in Vault)', style: TextStyle(color: Colors.white38)),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildSyncTab() {
    final st = _syncStatus;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          color: const Color(0xFF161B26),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: Colors.blueGrey.shade900),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      st?.configured == true ? Icons.cloud_done : Icons.cloud_off,
                      color: st?.configured == true ? Colors.tealAccent : Colors.orangeAccent,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      st?.configured == true ? 'Remote Synchronization Active' : 'Remote Sync Not Configured',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (st?.configured == true) ...[
                  Text('Backend: ${st?.backendType?.toUpperCase() ?? "Git"}', style: const TextStyle(color: Colors.white70)),
                  const SizedBox(height: 4),
                  Text('Remote: ${st?.remote ?? "-"}', style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.cyanAccent)),
                  const SizedBox(height: 4),
                  if (st?.lastSyncedAt != null)
                    Text('Last synced: ${DateTime.fromMillisecondsSinceEpoch(st!.lastSyncedAt! * 1000).toLocal()}', style: const TextStyle(fontSize: 12, color: Colors.white38)),
                ] else ...[
                  const Text(
                    'Sync your encrypted configuration vault across all your workstations using any private Git repo (GitHub, GitLab, Gitea) or local file share.',
                    style: TextStyle(color: Colors.white60, fontSize: 13),
                  ),
                ],
                if (st?.lastError != null) ...[
                  const SizedBox(height: 8),
                  Text('Error: ${st!.lastError}', style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
                ],
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.cloud_upload, size: 16),
                      label: const Text('Push to Remote'),
                      onPressed: st?.configured == true
                          ? () async {
                              try {
                                await widget.client.vaultSyncPush();
                                _load();
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Vault pushed to remote successfully')));
                              } catch (e, st) {
                                if (!mounted) return;
                                DiagnosticDialog.show(
                                  context,
                                  operation: 'Vault Push to Remote',
                                  error: e,
                                  stackTrace: st,
                                  directions: [
                                    'Verify remote Git repository URL and network connectivity.',
                                    'Ensure SSH private key or Personal Access Token has write/push permissions.',
                                    'Check for merge conflicts or uncommitted remote changes.',
                                  ],
                                );
                              }
                            }
                          : null,
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.cloud_download, size: 16),
                      label: const Text('Pull from Remote'),
                      onPressed: st?.configured == true
                          ? () async {
                              try {
                                final updated = await widget.client.vaultSyncPull();
                                _load();
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(updated ? 'Vault pulled and updated' : 'Vault is already up to date')));
                              } catch (e, st) {
                                if (!mounted) return;
                                DiagnosticDialog.show(
                                  context,
                                  operation: 'Vault Pull from Remote',
                                  error: e,
                                  stackTrace: st,
                                  directions: [
                                    'Verify remote repository URL and internet/Tailnet access.',
                                    'Check authentication credentials stored for remote sync.',
                                    'Ensure remote branch exists and is accessible.',
                                  ],
                                );
                              }
                            }
                          : null,
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.settings, size: 16),
                      label: const Text('Configure Backend'),
                      onPressed: _showConfigureSyncDialog,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  void _showConfigureSyncDialog() {
    final urlCtrl = TextEditingController(text: _syncStatus?.remote ?? '');
    final branchCtrl = TextEditingController(text: 'main');

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E2430),
        title: const Text('Configure Git Remote Sync'),
        content: SizedBox(
          width: 450,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(
                  labelText: 'Git Remote URL',
                  hintText: 'e.g. git@github.com:user/vault.git or https://...',
                ),
                autofocus: true,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: branchCtrl,
                decoration: const InputDecoration(labelText: 'Branch', hintText: 'main'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final url = urlCtrl.text.trim();
              if (url.isEmpty) return;
              final branch = branchCtrl.text.trim().isEmpty ? 'main' : branchCtrl.text.trim();
              Navigator.pop(ctx);
              try {
                await widget.client.vaultSyncConfigGit(remoteUrl: url, branch: branch);
                _load();
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed to configure: $e')));
              }
            },
            child: const Text('Save Configuration'),
          ),
        ],
      ),
    );
  }
}
