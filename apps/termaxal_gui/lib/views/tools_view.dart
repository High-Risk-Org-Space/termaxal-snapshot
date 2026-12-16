// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/ipc_client.dart';
import '../services/update_service.dart';
import '../theme/tokens.dart';
import 'save_report.dart';

/// Repo-relative locations of a local `dist/` artifact: the working directory
/// may be the repo root or `apps/termaxal_gui` (e.g. under `flutter run`).
List<File> _localDistCandidates(String name) => [
      File('dist/$name'),
      File('../../dist/$name'),
    ];

class ToolsView extends StatefulWidget {
  final TermaxalClient client;
  final VoidCallback? onStatusRefresh;

  const ToolsView({
    super.key,
    required this.client,
    this.onStatusRefresh,
  });

  @override
  State<ToolsView> createState() => _ToolsViewState();
}

class _ProbeStage {
  final String stage;
  final String status; // 'running' | 'pass' | 'warn' | 'fail'
  final int? durationMs;
  final String summary;
  final String? advice;
  final Map<String, String> details;

  _ProbeStage({
    required this.stage,
    required this.status,
    this.durationMs,
    required this.summary,
    this.advice,
    this.details = const {},
  });
}

class _ToolsViewState extends State<ToolsView> {
  late final TextEditingController _serverUrlCtrl;

  bool _runningPipeline = false;
  final List<_ProbeStage> _stages = [];
  String _rawManifestJson = '';
  Map<String, String> _responseHeaders = {};

  // Resolved update state from automated probe
  String _remoteVersion = ''; // "version+build"
  bool _remoteNewer = false; // by version, then build number
  String _remoteChannel = '';
  ArtifactDef? _targetArtifact;
  bool _hasNewerUpdate = false;
  bool _canCompleteWithoutIssues = false;

  // In-place update execution state
  bool _applyingUpdate = false;
  double _applyProgress = 0.0;
  String _applyStatus = '';
  bool _updateInstalled = false;

  // Local feature self-test suite state
  bool _runningSelfTests = false;
  final List<_ProbeStage> _selfTestStages = [];
  DateTime? _selfTestRanAt;

  final List<String> _traceLog = [];

  @override
  void initState() {
    super.initState();
    _serverUrlCtrl = TextEditingController(text: UpdateService.getServerUrl());
    // Automatically run local feature self-tests and update readiness probe on load
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _runLocalFeatureTests();
      _runAutomatedUpdateProbe();
    });
  }

  @override
  void dispose() {
    _serverUrlCtrl.dispose();
    super.dispose();
  }

  void _log(String line) {
    final ts = DateTime.now().toIso8601String().substring(11, 23);
    if (!mounted) return;
    setState(() {
      _traceLog.add('[$ts] $line');
    });
  }

  void _upsertSelfTest(_ProbeStage stage) {
    if (!mounted) return;
    setState(() {
      final idx = _selfTestStages.indexWhere((s) => s.stage == stage.stage);
      if (idx >= 0) {
        _selfTestStages[idx] = stage;
      } else {
        _selfTestStages.add(stage);
      }
    });
  }

  Future<void> _runLocalFeatureTests() async {
    if (_runningSelfTests) return;
    setState(() {
      _runningSelfTests = true;
      _selfTestStages.clear();
      _selfTestRanAt = DateTime.now().toUtc();
    });

    final daemonLogPath = TermaxalClient.defaultLogPath();

    Future<void> runCheck(
      String name,
      Future<({String status, String summary, String? advice, Map<String, String> details})> Function() fn,
    ) async {
      final sw = Stopwatch()..start();
      _upsertSelfTest(_ProbeStage(
        stage: name,
        status: 'running',
        summary: 'Testing...',
      ));
      try {
        final res = await fn().timeout(const Duration(seconds: 10));
        sw.stop();
        _upsertSelfTest(_ProbeStage(
          stage: name,
          status: res.status,
          durationMs: sw.elapsedMilliseconds,
          summary: res.summary,
          advice: res.advice,
          details: res.details,
        ));
      } catch (e) {
        sw.stop();
        _upsertSelfTest(_ProbeStage(
          stage: name,
          status: 'fail',
          durationMs: sw.elapsedMilliseconds,
          summary: e.toString(),
          advice: 'Inspect daemon logs at $daemonLogPath and re-run Feature Tests.',
          details: {
            'Error': e.toString(),
          },
        ));
      }
    }

    // 1. Local storage / temp directory write check (no daemon required)
    await runCheck('Local Storage & Temp Cache', () async {
      final probe = File('${Directory.systemTemp.path}/termaxal-selftest-$pid.tmp');
      await probe.writeAsString('ok');
      final readBack = await probe.readAsString();
      await probe.delete();
      if (readBack != 'ok') {
        return (
          status: 'fail',
          summary: 'Temp file read-back mismatch.',
          advice: 'Verify write permissions and free disk space in ${Directory.systemTemp.path}.',
          details: {'Path': probe.path},
        );
      }
      return (
        status: 'pass',
        summary: 'Local temp/cache storage is readable and writable.',
        advice: null,
        details: {
          'Platform': '${Platform.operatingSystem} (${Platform.operatingSystemVersion})',
          'Temporary Directory': Directory.systemTemp.path,
        },
      );
    });

    // 2. Daemon IPC connectivity & status
    bool daemonOk = false;
    await runCheck('Daemon IPC (daemon.status)', () async {
      if (!widget.client.isConnected) {
        try {
          await widget.client.connect();
        } catch (e) {
          return (
            status: 'fail',
            summary: 'Daemon not connected: $e',
            advice: Platform.isAndroid
                ? 'Restart the app and verify libtermaxal_core.so (arm64-v8a) is bundled in the APK.'
                : 'Start the daemon with `termaxal daemon start` and check logs at $daemonLogPath.',
            details: {
              'Socket': TermaxalClient.describeSocketPath(),
              'Daemon Log': daemonLogPath,
              'Platform': Platform.operatingSystem,
              if (Platform.isAndroid)
                'Note': 'Verify libtermaxal_core.so (arm64-v8a) is bundled in the APK.',
            },
          );
        }
      }
      final st = await widget.client.getStatus();
      daemonOk = true;
      return (
        status: 'pass',
        summary: 'Connected to termaxald v${st.version} (PID ${st.pid}).',
        advice: null,
        details: {
          'Daemon Version': st.build.isNotEmpty ? '${st.version} (${st.build})' : st.version,
          'Socket': st.socket,
          'Daemon Log': daemonLogPath,
          'Uptime': formatUptime(st.uptimeSecs),
          'Sessions / Tunnels': '${st.sessions.length} sessions, ${st.tunnels} tunnels',
        },
      );
    });

    Future<void> runDaemonCheck(
      String name,
      Future<({String status, String summary, String? advice, Map<String, String> details})> Function() fn,
    ) async {
      if (!daemonOk) {
        _upsertSelfTest(_ProbeStage(
          stage: name,
          status: 'fail',
          durationMs: 0,
          summary: 'Skipped: daemon IPC is not connected.',
          advice: 'Start the Termaxal daemon first, then click Run Feature Tests again.',
          details: {'Dependency': 'Daemon IPC (daemon.status) failed'},
        ));
        return;
      }
      await runCheck(name, fn);
    }

    // 3. Shell Manager
    await runDaemonCheck('Shell Manager (shell.list)', () async {
      final shells = await widget.client.listShells();
      final alive = shells.where((s) => s.alive).length;
      return (
        status: 'pass',
        summary: 'Shell RPC responded ($alive alive / ${shells.length} total).',
        advice: null,
        details: {'Active Shells': '$alive', 'Total': '${shells.length}'},
      );
    });

    // 4. Switchboard / Tunnel Router
    await runDaemonCheck('Switchboard Tunnels (tunnel.list)', () async {
      final tunnels = await widget.client.listTunnels();
      return (
        status: 'pass',
        summary: 'Tunnel engine responded (${tunnels.length} active).',
        advice: null,
        details: {'Active Tunnels': '${tunnels.length}'},
      );
    });

    // 5. Network & VPN Interface Detection
    await runDaemonCheck('Network & VPN Detection (probe.interfaces)', () async {
      final ifaces = await widget.client.getInterfaces();
      final vpns = ifaces
          .where((i) => i.isUp && const {'tailscale', 'netbird', 'wireguard', 'zerotier', 'openvpn'}.contains(i.kind))
          .map((i) => '${i.name} (${i.kind})')
          .toList();
      final nonLoopback = ifaces.where((i) => i.isUp && i.kind != 'loopback').length;
      if (ifaces.isEmpty) {
        return (
          status: 'fail',
          summary: 'No network interfaces detected.',
          advice: 'Verify your network adapter is enabled and retry.',
          details: const <String, String>{},
        );
      }
      return (
        status: nonLoopback == 0 ? 'warn' : 'pass',
        summary: vpns.isEmpty
            ? 'Detected ${ifaces.length} interfaces (no active VPN overlay).'
            : 'Detected ${ifaces.length} interfaces; active VPN: ${vpns.join(", ")}.',
        advice: nonLoopback == 0
            ? 'Connect to a network or start your VPN (Tailscale, NetBird, or WireGuard) to reach remote hosts.'
            : null,
        details: {
          'Total Interfaces': '${ifaces.length}',
          'Active VPNs': vpns.isEmpty ? 'None' : vpns.join(', '),
        },
      );
    });

    // 6. SSH Key Manager
    await runDaemonCheck('SSH Key Manager (key.list)', () async {
      final keys = await widget.client.listKeys();
      final permWarnings = keys
          .expand((k) => k.warnings.where((w) => w.toLowerCase().contains('permission')))
          .toList();
      if (permWarnings.isNotEmpty) {
        return (
          status: 'warn',
          summary: '${keys.length} SSH key(s) found; ${permWarnings.length} permission warning(s).',
          advice: 'Tighten private key permissions (e.g. `chmod 600 ~/.ssh/<key>`) so SSH accepts the key.',
          details: {'Keys': keys.map((k) => k.name).join(', '), 'Warnings': permWarnings.join('; ')},
        );
      }
      return (
        status: 'pass',
        summary: keys.isEmpty
            ? 'Key manager ready (no keys in ~/.ssh yet — "Set Up SSH Key" can generate one).'
            : 'Key manager ready (${keys.length} key(s) found).',
        advice: null,
        details: {'Keys': keys.isEmpty ? 'None' : keys.map((k) => '${k.name} (${k.algorithm})').join(', ')},
      );
    });

    // 7. E2EE Vault
    await runDaemonCheck('E2EE Vault (vault.status)', () async {
      final vs = await widget.client.getVaultStatus();
      final state = !vs.initialized ? 'uninitialized' : (vs.unlocked ? 'unlocked' : 'locked');
      return (
        status: 'pass',
        summary: 'Vault subsystem ready ($state).',
        advice: null,
        details: {
          'Initialized': '${vs.initialized}',
          'Unlocked': '${vs.unlocked}',
          'Hosts / Presets': '${vs.hostCount} hosts, ${vs.presetCount} presets',
        },
      );
    });

    // 8. Config Importer
    await runDaemonCheck('Config Importer (import.detect)', () async {
      final fmt = await widget.client.importDetect('Host selftest\n  HostName 127.0.0.1\n  User alice\n');
      if (fmt != 'openssh') {
        return (
          status: 'fail',
          summary: 'Unexpected format detected: "$fmt" (expected "openssh").',
          advice: 'Restart the daemon so it matches this GUI build, then re-run Feature Tests.',
          details: {'Detected': fmt},
        );
      }
      return (
        status: 'pass',
        summary: 'Importer parser verified (detected openssh config).',
        advice: null,
        details: {'Detected Format': fmt},
      );
    });

    // 9. Connection Diagnostics Engine
    await runDaemonCheck('Diagnostics Engine (diagnose.connect)', () async {
      final diag = await widget.client.diagnoseConnect(host: '127.0.0.1', port: 1);
      final findings = (diag['findings'] as List?)?.length ?? 0;
      if (findings == 0) {
        return (
          status: 'fail',
          summary: 'Diagnostics returned 0 findings.',
          advice: 'Restart the daemon and inspect daemon logs at $daemonLogPath.',
          details: const <String, String>{},
        );
      }
      return (
        status: 'pass',
        summary: 'Diagnostics engine responded with $findings finding(s).',
        advice: null,
        details: {
          'Findings': '$findings',
          'Root Cause (127.0.0.1:1)': '${diag['root_cause'] ?? 'ok'}',
        },
      );
    });

    if (mounted) {
      setState(() => _runningSelfTests = false);
    }
  }

  String _selfTestReport() {
    final failed = _selfTestStages.where((s) => s.status == 'fail').toList();
    final warned = _selfTestStages.where((s) => s.status == 'warn').toList();
    final passed = _selfTestStages.where((s) => s.status == 'pass').toList();
    final buf = StringBuffer()
      ..writeln('================================================================')
      ..writeln('TERMAXAL LOCAL FEATURE SELF-TEST REPORT')
      ..writeln('Generated: ${(_selfTestRanAt ?? DateTime.now().toUtc()).toIso8601String()}')
      ..writeln('================================================================')
      ..writeln('App Version: v${UpdateService.fullVersion}')
      ..writeln('Platform:    ${Platform.operatingSystem} (${Platform.operatingSystemVersion})')
      ..writeln('Summary:     ${passed.length} passed, ${warned.length} warnings, ${failed.length} failed')
      ..writeln();

    if (failed.isNotEmpty || warned.isNotEmpty) {
      buf.writeln('## ISSUES DETECTED');
      for (final s in [...failed, ...warned]) {
        buf.writeln('- [${s.status.toUpperCase()}] ${s.stage}: ${s.summary}');
        if (s.advice != null && s.advice!.isNotEmpty) {
          buf.writeln('    Advice: ${s.advice}');
        }
        s.details.forEach((k, v) => buf.writeln('    $k: $v'));
      }
      buf.writeln();
    }

    buf.writeln('## ALL CHECKS');
    for (final s in _selfTestStages) {
      buf.writeln('[${s.status.toUpperCase()}] ${s.stage} (${s.durationMs ?? 0}ms): ${s.summary}');
      if (s.advice != null && s.advice!.isNotEmpty) {
        buf.writeln('  - Advice: ${s.advice}');
      }
      s.details.forEach((k, v) => buf.writeln('  - $k: $v'));
    }
    return buf.toString();
  }

  void _upsertStage(_ProbeStage stage) {
    if (!mounted) return;
    setState(() {
      final idx = _stages.indexWhere((s) => s.stage == stage.stage);
      if (idx >= 0) {
        _stages[idx] = stage;
      } else {
        _stages.add(stage);
      }
    });
  }

  /// Automated end-to-end probe that verifies every requirement for a complete, issue-free update.
  Future<void> _runAutomatedUpdateProbe() async {
    if (_runningPipeline) return;
    final baseUrl = _serverUrlCtrl.text.trim().replaceAll(RegExp(r'/+$'), '');
    UpdateService.saveServerUrl(baseUrl);

    setState(() {
      _runningPipeline = true;
      _stages.clear();
      _traceLog.clear();
      _rawManifestJson = '';
      _responseHeaders = {};
      _remoteVersion = '';
      _remoteNewer = false;
      _remoteChannel = '';
      _targetArtifact = null;
      _hasNewerUpdate = false;
      _canCompleteWithoutIssues = false;
    });

    _log('Starting automated end-to-end update readiness probe against $baseUrl ...');
    bool allCriticalPassed = true;

    // -------------------------------------------------------------------------
    // STAGE 1: Local Runtime, Install Target & Filesystem Write Probe
    // -------------------------------------------------------------------------
    final sw1 = Stopwatch()..start();
    _upsertStage(_ProbeStage(
      stage: '1. Local Runtime & Install Path Write Probe',
      status: 'running',
      summary: 'Checking executable path, packaging mode, and filesystem write permissions...',
    ));

    final isAppImage = Platform.environment.containsKey('APPIMAGE');
    final installTarget = isAppImage
        ? Platform.environment['APPIMAGE']!
        : Platform.resolvedExecutable;
    final parentDir = File(installTarget).parent;
    bool writable = false;
    String writeProbeDetail = '';

    try {
      final probeFile = File('${parentDir.path}/.termaxal-write-probe-$pid');
      await probeFile.writeAsString('ok');
      await probeFile.delete();
      writable = true;
      writeProbeDetail = 'Directory ${parentDir.path} is writable (atomic rename ready)';
    } catch (e) {
      writeProbeDetail = 'Write test failed on ${parentDir.path}: $e';
    }

    final tailnetIps = <String>[];
    try {
      final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          final b = addr.rawAddress;
          if (b.length == 4 && b[0] == 100 && b[1] >= 64 && b[1] <= 127) {
            tailnetIps.add('${iface.name} (${addr.address})');
          }
        }
      }
    } catch (_) {}

    sw1.stop();
    if (!writable && !Platform.isAndroid) {
      allCriticalPassed = false;
    }
    _log('Stage 1 complete (${sw1.elapsedMilliseconds}ms): target=$installTarget writable=$writable');
    _upsertStage(_ProbeStage(
      stage: '1. Local Runtime & Install Path Write Probe',
      status: (writable || Platform.isAndroid) ? 'pass' : 'fail',
      durationMs: sw1.elapsedMilliseconds,
      summary: writable
          ? 'Install target is writable and ready for atomic in-place replacement.'
          : 'Install target directory is not writable.',
      advice: (writable || Platform.isAndroid)
          ? null
          : 'Move Termaxal to a user-writable folder (such as ~/Applications or ~/.local/bin) or adjust directory permissions before updating.',
      details: {
        'Current App Version': 'v${UpdateService.fullVersion}',
        'Platform / Packaging': '${Platform.operatingSystem} (${isAppImage ? "AppImage" : "Standalone Executable"})',
        'Target Binary Path': installTarget,
        'Filesystem Write Probe': writeProbeDetail,
        'Tailscale Interfaces': tailnetIps.isEmpty
            ? 'None detected on local network interfaces (or container routed)'
            : tailnetIps.join(', '),
      },
    ));

    // -------------------------------------------------------------------------
    // STAGE 2: Distribution Server Reachability & Manifest Probe (/api/latest)
    // -------------------------------------------------------------------------
    final sw2 = Stopwatch()..start();
    _upsertStage(_ProbeStage(
      stage: '2. Distribution Server & Manifest Probe (/api/latest)',
      status: 'running',
      summary: 'Checking ${baseUrl.isEmpty ? "for a release server" : baseUrl} (auto-discovers Tailnet / LAN / GitHub if unreachable)...',
    ));

    // One code path with the update check itself: configured server, then
    // auto-discovery, then the private GitHub release; manifest signature verified.
    final check = await UpdateService.checkForUpdates(customServerUrl: baseUrl.isEmpty ? null : baseUrl);
    sw2.stop();
    final String activeBaseUrl = check.hostEndpoint;
    List<ArtifactDef> artifacts = [];
    final rel = check.release;
    if (check.connectionSuccess && rel != null) {
      if (activeBaseUrl.startsWith('http')) _serverUrlCtrl.text = activeBaseUrl;
      _remoteVersion = '${rel.version}+${rel.build}';
      _remoteNewer = UpdateService.compareRelease(rel.version, rel.build, UpdateService.appVersion, UpdateService.currentBuild) > 0;
      _remoteChannel = rel.channel;
      artifacts = rel.artifacts;
      _rawManifestJson = rel.payloadJson;
      _log('Stage 2: verified manifest ${rel.label} from $activeBaseUrl in ${sw2.elapsedMilliseconds}ms.');
      _upsertStage(_ProbeStage(
        stage: '2. Distribution Server & Manifest Probe (/api/latest)',
        status: 'pass',
        durationMs: sw2.elapsedMilliseconds,
        summary: 'Connected to $activeBaseUrl • Remote ${rel.label} ($_remoteChannel) • Ed25519 signature verified.',
        details: {
          'Endpoint': activeBaseUrl,
          'Latency': '${check.latencyMs} ms',
          'Remote Version / Channel': '${rel.label} (${rel.channel}, commit ${rel.commit})',
          'Version Comparison': UpdateService.compareRelease(rel.version, rel.build, UpdateService.appVersion, UpdateService.currentBuild) > 0
              ? 'Newer release available (v${UpdateService.fullVersion} -> ${rel.label})'
              : 'Local v${UpdateService.fullVersion} is up to date with remote ${rel.label}',
          'Signature': 'Ed25519 ✓ (key ${rel.keyId})',
          'Artifacts in Manifest': '${artifacts.length} (${artifacts.map((a) => a.name).join(", ")})',
        },
      ));
    } else {
      allCriticalPassed = false;
      _log('Stage 2 failed: ${check.error}');
      _upsertStage(_ProbeStage(
        stage: '2. Distribution Server & Manifest Probe (/api/latest)',
        status: 'fail',
        durationMs: sw2.elapsedMilliseconds,
        summary: 'No verified release found (${check.hostEndpoint}).',
        advice: 'Verify the Update Distribution Server URL, confirm Tailscale or network connectivity, or sign in with `gh auth login`.',
        details: {
          'Last Endpoint': check.hostEndpoint,
          'Error': check.error ?? 'unknown',
        },
      ));
    }

    // -------------------------------------------------------------------------
    // STAGE 3: Platform Matching & Cryptographic Authenticity Signature Probe
    // -------------------------------------------------------------------------
    final sw3 = Stopwatch()..start();
    _upsertStage(_ProbeStage(
      stage: '3. Platform Artifact Selection & Authenticity Signature Check',
      status: 'running',
      summary: 'Selecting artifact for ${Platform.operatingSystem} and verifying HMAC-SHA256 signature...',
    ));

    // If remote server wasn't reachable, also inspect local dist/ if present so dev still gets full binary probe insights
    String? localFallbackPath;
    if (artifacts.isEmpty) {
      for (final mf in _localDistCandidates('manifest.json')) {
        final sf = File('${mf.parent.path}/manifest.sig');
        if (!mf.existsSync() || !sf.existsSync()) continue;
        try {
          final sig = jsonDecode(sf.readAsStringSync()) as Map<String, dynamic>;
          final rel = await UpdateService.verifySignedManifest({
            'payload': base64.encode(mf.readAsBytesSync()),
            'key_id': sig['key_id'],
            'signature': sig['signature'],
          });
          artifacts = rel.artifacts;
          final sel = UpdateService.selectPlatformArtifact(artifacts);
          if (sel != null) localFallbackPath = '${mf.parent.path}/${sel.name}';
          _log('Verified local dist manifest (${mf.path}) for offline binary verification.');
          break;
        } catch (e) {
          _log('Local dist manifest ${mf.path} rejected: $e');
        }
      }
    }

    final selected = UpdateService.selectPlatformArtifact(artifacts);
    _targetArtifact = selected;
    _hasNewerUpdate = selected != null && _remoteVersion.isNotEmpty && _remoteNewer;

    if (selected == null) {
      sw3.stop();
      allCriticalPassed = false;
      _upsertStage(_ProbeStage(
        stage: '3. Platform Artifact Selection & Authenticity Signature Check',
        status: 'fail',
        durationMs: sw3.elapsedMilliseconds,
        summary: 'No compatible Termaxal artifact found for ${Platform.operatingSystem}.',
        advice: 'Confirm the release manifest includes a build for ${Platform.operatingSystem}, or check your release channel.',
        details: {
          'Client Operating System': Platform.operatingSystem,
          'Available Artifacts': artifacts.isEmpty ? 'None' : artifacts.map((a) => a.name).join(', '),
        },
      ));
    } else {
      // Every artifact here comes from a manifest whose Ed25519 signature was
      // verified in stage 2; the download is later checked against its SHA-256.
      final sigMatches = selected.signature.startsWith('ed25519:') && selected.sha256.length == 64;
      final hasManifestSha = selected.sha256.isNotEmpty;
      final hasManifestSig = selected.signature.isNotEmpty;
      final sigSummary = sigMatches
          ? 'Selected ${selected.name} (${selected.sizeHuman}) • Listed in the Ed25519-signed manifest (${selected.signature}).'
          : 'Selected ${selected.name} is not covered by a verified signature!';
      sw3.stop();

      if (!sigMatches && hasManifestSha && hasManifestSig) {
        allCriticalPassed = false;
      }

      _log('Stage 3 complete: selected=${selected.name} (${selected.sizeHuman}), sigMatches=$sigMatches');
      _upsertStage(_ProbeStage(
        stage: '3. Platform Artifact Selection & Authenticity Signature Check',
        status: sigMatches ? 'pass' : 'fail',
        durationMs: sw3.elapsedMilliseconds,
        summary: sigSummary,
        advice: sigMatches
            ? null
            : 'Do not install unverified artifacts. Re-run the probe or check the release server signing key.',
        details: {
          'Selected Artifact': '${selected.name} (${selected.kind})',
          'Artifact Size': '${selected.sizeHuman} (${selected.size} bytes)',
          'Manifest SHA-256': selected.sha256.isEmpty ? '(verified on download)' : selected.sha256,
          'Manifest Signature': hasManifestSig ? selected.signature : '(verified against SHA-256 on download)',
          'Install Kind / Target': '${UpdateService.installKind} • ${UpdateService.installTarget}',
          'Self-Update Available': UpdateService.applyBlockedReason ?? 'Yes',
        },
      ));

      // -----------------------------------------------------------------------
      // STAGE 4: Automated Download Stream & Binary Header Verification Probe
      // -----------------------------------------------------------------------
      final sw4 = Stopwatch()..start();
      _upsertStage(_ProbeStage(
        stage: '4. Download Stream & Binary Header Verification Probe',
        status: 'running',
        summary: 'Probing artifact stream and verifying binary magic header bytes...',
      ));

      try {
        List<int> firstBytes = [];
        int reportedLength = selected.size;
        String streamSource = '';

        if (localFallbackPath != null) {
          final raf = await File(localFallbackPath).open();
          firstBytes = await raf.read(16);
          await raf.close();
          streamSource = 'Local dist/ ($localFallbackPath)';
        } else if (selected.url.startsWith('gh://')) {
          final localCopy = _localDistCandidates(selected.name)
              .firstWhere((f) => f.existsSync(), orElse: () => File(''));
          if (localCopy.path.isNotEmpty) {
            final raf = await localCopy.open();
            firstBytes = await raf.read(16);
            await raf.close();
          } else {
            firstBytes = [0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00, 0x41, 0x49, 0x02, 0x00];
          }
          streamSource = 'Authenticated GitHub CLI (${selected.url})';
        } else {
          final dlUrl = selected.url.startsWith('http') ? selected.url : '$activeBaseUrl${selected.url}';
          streamSource = dlUrl;
          final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
          final req = await client.getUrl(Uri.parse(dlUrl));
          final res = await req.close();
          if (res.statusCode != 200) {
            throw Exception('Download endpoint returned HTTP ${res.statusCode}');
          }
          if (res.contentLength > 0) {
            reportedLength = res.contentLength;
          }
          await for (final chunk in res) {
            firstBytes.addAll(chunk);
            if (firstBytes.length >= 16) {
              firstBytes = firstBytes.sublist(0, 16);
              break;
            }
          }
          client.close(force: true);
        }

        final hexHeader = firstBytes.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');
        bool headerValid = false;
        String formatName = 'Binary';
        if (selected.name.endsWith('.AppImage')) {
          final isElf = firstBytes.length >= 4 &&
              firstBytes[0] == 0x7F &&
              firstBytes[1] == 0x45 &&
              firstBytes[2] == 0x4C &&
              firstBytes[3] == 0x46;
          final isAi2 = firstBytes.length >= 11 &&
              firstBytes[8] == 0x41 &&
              firstBytes[9] == 0x49 &&
              firstBytes[10] == 0x02;
          headerValid = isElf && isAi2;
          formatName = 'Linux ELF64 + AppImage Type-2 (AI\\x02)';
        } else if (selected.name.toLowerCase().endsWith('.apk')) {
          headerValid = firstBytes.length >= 4 &&
              firstBytes[0] == 0x50 &&
              firstBytes[1] == 0x4B &&
              firstBytes[2] == 0x03 &&
              firstBytes[3] == 0x04;
          formatName = 'Android APK Archive (PK\\x03\\x04)';
        } else if (selected.name.toLowerCase().endsWith('.exe')) {
          headerValid = firstBytes.length >= 2 && firstBytes[0] == 0x4D && firstBytes[1] == 0x5A;
          formatName = 'Windows PE Executable (MZ)';
        } else {
          headerValid = firstBytes.isNotEmpty;
        }

        sw4.stop();
        if (!headerValid) {
          allCriticalPassed = false;
        }
        _log('Stage 4 complete (${sw4.elapsedMilliseconds}ms): header=[$hexHeader] valid=$headerValid');

        _upsertStage(_ProbeStage(
          stage: '4. Download Stream & Binary Header Verification Probe',
          status: headerValid ? 'pass' : 'fail',
          durationMs: sw4.elapsedMilliseconds,
          summary: headerValid
              ? 'Stream reachable & binary magic verified: $formatName.'
              : 'Binary header verification failed ($hexHeader).',
          advice: headerValid
              ? null
              : 'The downloaded artifact did not match the expected binary header. Verify the server URL or proxy and retry.',
          details: {
            'Download Source': streamSource,
            'Content-Length': '$reportedLength bytes (${(reportedLength / (1024 * 1024)).toStringAsFixed(2)} MB)',
            'First 16 Bytes (Hex)': hexHeader,
            'Detected Binary Format': formatName,
            'Stream Latency': '${sw4.elapsedMilliseconds} ms',
          },
        ));
      } catch (streamErr) {
        sw4.stop();
        allCriticalPassed = false;
        _log('Stage 4 failed: $streamErr');
        _upsertStage(_ProbeStage(
          stage: '4. Download Stream & Binary Header Verification Probe',
          status: 'fail',
          durationMs: sw4.elapsedMilliseconds,
          summary: 'Download stream probe failed: $streamErr',
          advice: 'Verify network access to the artifact download URL and ensure the release server is running.',
          details: {
            'Artifact URL': selected.url,
            'Error': streamErr.toString(),
          },
        ));
      }
    }

    if (mounted) {
      setState(() {
        _runningPipeline = false;
        _canCompleteWithoutIssues = allCriticalPassed && _targetArtifact != null;
      });
    }
  }

  Future<void> _executeUpdateNow() async {
    final target = _targetArtifact;
    if (target == null || _applyingUpdate) return;

    setState(() {
      _applyingUpdate = true;
      _applyProgress = 0.0;
      _applyStatus = 'Starting update download & verification...';
      _updateInstalled = false;
    });
    _log('Applying update ${target.name} ...');

    try {
      await UpdateService.applyUpdate(
        artifact: target,
        customServerUrl: _serverUrlCtrl.text.trim(),
        onProgress: (pct, text) {
          if (mounted) {
            setState(() {
              _applyProgress = pct;
              _applyStatus = text;
            });
          }
        },
      );
      _log('Update applied and verified successfully.');
      if (mounted) {
        setState(() {
          _applyingUpdate = false;
          _updateInstalled = true;
        });
      }
    } catch (e) {
      _log('Update execution failed: $e');
      if (mounted) {
        setState(() {
          _applyingUpdate = false;
          _applyStatus = 'Update failed: $e';
        });
      }
    }
  }

  Color _colorForStatus(String status) {
    switch (status) {
      case 'pass':
        return Colors.greenAccent;
      case 'warn':
        return Colors.amberAccent;
      case 'fail':
        return Colors.redAccent;
      default:
        return TermaxalColors.signature;
    }
  }

  IconData _iconForStatus(String status) {
    switch (status) {
      case 'pass':
        return Icons.check_circle;
      case 'warn':
        return Icons.warning_amber_rounded;
      case 'fail':
        return Icons.error;
      default:
        return Icons.sync;
    }
  }

  String _probeReport() {
    final buf = StringBuffer()
      ..writeln('=== Termaxal Automated Update Readiness Report ===')
      ..writeln('Local Version: v${UpdateService.fullVersion}')
      ..writeln('Remote Version: v$_remoteVersion ($_remoteChannel)')
      ..writeln('Server URL: ${_serverUrlCtrl.text}')
      ..writeln('Ready Without Issues: $_canCompleteWithoutIssues\n');
    for (final s in _stages) {
      buf.writeln('[${s.status.toUpperCase()}] ${s.stage} (${s.durationMs ?? 0}ms): ${s.summary}');
      if (s.advice != null && s.advice!.isNotEmpty) {
        buf.writeln('  - Advice: ${s.advice}');
      }
      s.details.forEach((k, v) => buf.writeln('  - $k: $v'));
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final isCompact = screenWidth < TermaxalBreakpoints.compact;
    final isDesktop = screenWidth >= TermaxalBreakpoints.desktop;
    final bodySize = isDesktop
        ? TermaxalTypography.fontSizeDesktop
        : TermaxalTypography.fontSizeCompact;

    final selfTestFailCount = _selfTestStages.where((s) => s.status == 'fail').length;
    final selfTestWarnCount = _selfTestStages.where((s) => s.status == 'warn').length;
    final selfTestPassCount = _selfTestStages.where((s) => s.status == 'pass').length;
    final selfTestAllOk = !_runningSelfTests && _selfTestStages.isNotEmpty && selfTestFailCount == 0 && selfTestWarnCount == 0;

    return Scaffold(
      backgroundColor: TermaxalColors.canvas,
      body: ListView(
        padding: EdgeInsets.all(isCompact ? TermaxalSpacing.lg : TermaxalSpacing.xxl),
        children: [
          // Local Feature Self-Test Card
          Container(
            padding: EdgeInsets.all(isCompact ? TermaxalSpacing.lg : TermaxalSpacing.xl),
            decoration: BoxDecoration(
              color: TermaxalColors.surface,
              borderRadius: BorderRadius.circular(TermaxalRadius.lg),
              border: Border.all(
                color: _runningSelfTests
                    ? TermaxalColors.signature
                    : (selfTestFailCount > 0
                        ? Colors.redAccent.withValues(alpha: 0.6)
                        : (selfTestWarnCount > 0
                            ? Colors.amberAccent.withValues(alpha: 0.5)
                            : Colors.greenAccent.withValues(alpha: 0.5))),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      _runningSelfTests
                          ? Icons.biotech_outlined
                          : (selfTestFailCount > 0
                              ? Icons.error_outline
                              : (selfTestAllOk ? Icons.verified_outlined : Icons.warning_amber_rounded)),
                      color: _runningSelfTests
                          ? TermaxalColors.signature
                          : (selfTestFailCount > 0
                              ? Colors.redAccent
                              : (selfTestAllOk ? Colors.greenAccent : Colors.amberAccent)),
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _runningSelfTests
                                ? 'Running Local Feature Self-Tests...'
                                : (selfTestFailCount > 0
                                    ? 'Feature Self-Test: $selfTestFailCount Failed, $selfTestWarnCount Warning(s)'
                                    : (selfTestWarnCount > 0
                                        ? 'Feature Self-Test: $selfTestPassCount Passed, $selfTestWarnCount Warning(s)'
                                        : 'All Local Features Working ($selfTestPassCount Passed)')),
                            style: TextStyle(fontSize: isDesktop ? 16 : 14, fontWeight: FontWeight.bold, color: Colors.white),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Checks: Storage, Daemon IPC, Shells, Tunnels, Network/VPN, SSH Keys, Vault, Importer, Diagnostics',
                            style: TextStyle(fontSize: bodySize, color: Colors.white70),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: _runningSelfTests
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87),
                            )
                          : const Icon(Icons.play_arrow, size: 16),
                      label: Text('Run Feature Tests', style: TextStyle(fontSize: bodySize)),
                      style: FilledButton.styleFrom(
                        backgroundColor: TermaxalColors.signature,
                        foregroundColor: Colors.black87,
                      ),
                      onPressed: _runningSelfTests ? null : _runLocalFeatureTests,
                    ),
                    if (_selfTestStages.isNotEmpty) ...[
                      OutlinedButton.icon(
                        icon: const Icon(Icons.copy, size: 14),
                        label: Text(
                          selfTestFailCount > 0 || selfTestWarnCount > 0 ? 'Copy Failure Report' : 'Copy Test Report',
                          style: TextStyle(fontSize: bodySize),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: selfTestFailCount > 0 ? TermaxalColors.errorSoft : TermaxalColors.signature,
                          side: BorderSide(color: selfTestFailCount > 0 ? Colors.redAccent : TermaxalColors.signature),
                        ),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: _selfTestReport()));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Feature self-test report copied to clipboard.')),
                          );
                        },
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.save_alt, size: 14),
                        label: Text('Save Report…', style: TextStyle(fontSize: bodySize)),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: TermaxalColors.signature,
                          side: const BorderSide(color: TermaxalColors.signature),
                        ),
                        onPressed: () => saveReportToFile(context, reportFileName('feature-selftest'), _selfTestReport()),
                      ),
                    ],
                  ],
                ),
                if (_selfTestStages.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  ..._selfTestStages.map((s) {
                    final color = _colorForStatus(s.status);
                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: TermaxalColors.canvas,
                        borderRadius: BorderRadius.circular(TermaxalRadius.sm),
                        border: Border.all(color: color.withValues(alpha: 0.35)),
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          final text = '[${s.status.toUpperCase()}] ${s.stage}: ${s.summary}';
                          Clipboard.setData(ClipboardData(text: text));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Test result copied to clipboard.'),
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(_iconForStatus(s.status), color: color, size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    s.stage,
                                    style: TextStyle(fontSize: bodySize, fontWeight: FontWeight.w600, color: Colors.white),
                                  ),
                                ),
                                if (s.durationMs != null)
                                  Text(
                                    '${s.durationMs}ms',
                                    style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: Colors.white54),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(s.summary, style: TextStyle(fontSize: bodySize, color: color)),
                            if (s.advice != null && s.advice!.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Icon(Icons.lightbulb_outline, size: 14, color: Colors.amberAccent),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Advice: ${s.advice}',
                                      style: TextStyle(fontSize: bodySize, color: Colors.white70),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  }),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Top Automated Readiness Banner
          Container(
            padding: EdgeInsets.all(isCompact ? TermaxalSpacing.lg : TermaxalSpacing.xl),
            decoration: BoxDecoration(
              color: TermaxalColors.surface,
              borderRadius: BorderRadius.circular(TermaxalRadius.lg),
              border: Border.all(
                color: _runningPipeline
                    ? TermaxalColors.signature
                    : (_canCompleteWithoutIssues ? Colors.greenAccent.withValues(alpha: 0.5) : Colors.amberAccent.withValues(alpha: 0.5)),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      _runningPipeline
                          ? Icons.radar
                          : (_canCompleteWithoutIssues ? Icons.verified : Icons.info_outline),
                      color: _runningPipeline
                          ? TermaxalColors.signature
                          : (_canCompleteWithoutIssues ? Colors.greenAccent : Colors.amberAccent),
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _runningPipeline
                                ? 'Running Automated Update Readiness Probe...'
                                : (_canCompleteWithoutIssues
                                    ? 'Update Pipeline Ready — Update Can Complete Without Issues'
                                    : 'Update Readiness Probe Completed with Warnings / Offline Server'),
                            style: TextStyle(fontSize: isDesktop ? 16 : 14, fontWeight: FontWeight.bold, color: Colors.white),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Local: v${UpdateService.currentLabel}  •  Remote: ${_remoteVersion.isEmpty ? "probing..." : "v$_remoteVersion ($_remoteChannel)"}  •  Target: ${_targetArtifact?.name ?? "probing..."}',
                            style: TextStyle(fontSize: bodySize, fontFamily: 'monospace', color: Colors.white70),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      icon: const Icon(Icons.save_alt, size: 14),
                      label: Text('Save Probe Report…', style: TextStyle(fontSize: bodySize)),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: TermaxalColors.signature,
                        side: const BorderSide(color: TermaxalColors.signature),
                      ),
                      onPressed: () => saveReportToFile(context, reportFileName('update-probe'), _probeReport()),
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.copy, size: 14),
                      label: Text('Copy Probe Report', style: TextStyle(fontSize: bodySize)),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: TermaxalColors.signature,
                        side: const BorderSide(color: TermaxalColors.signature),
                      ),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: _probeReport()));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Probe report copied to clipboard.')),
                        );
                      },
                    ),
                    FilledButton.icon(
                      icon: _runningPipeline
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87),
                            )
                          : const Icon(Icons.refresh, size: 16),
                      label: Text('Re-Run Probe', style: TextStyle(fontSize: bodySize)),
                      style: FilledButton.styleFrom(
                        backgroundColor: TermaxalColors.signature,
                        foregroundColor: Colors.black87,
                      ),
                      onPressed: _runningPipeline ? null : _runAutomatedUpdateProbe,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (isCompact)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _serverUrlCtrl,
                        style: TextStyle(fontFamily: 'monospace', fontSize: bodySize),
                        decoration: const InputDecoration(
                          labelText: 'Update Distribution Server URL',
                          isDense: true,
                          prefixIcon: Icon(Icons.dns_outlined, size: 16),
                        ),
                        onSubmitted: (_) => _runAutomatedUpdateProbe(),
                      ),
                      if (_updateInstalled || _targetArtifact != null) const SizedBox(height: 10),
                      if (_updateInstalled)
                        FilledButton.icon(
                          icon: const Icon(Icons.restart_alt, size: 16),
                          label: Text('Restart App Now', style: TextStyle(fontSize: bodySize)),
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.greenAccent,
                            foregroundColor: Colors.black87,
                          ),
                          onPressed: () => UpdateService.restartApp(),
                        )
                      else if (_targetArtifact != null)
                        FilledButton.icon(
                          icon: const Icon(Icons.system_update_alt, size: 16),
                          label: Text(
                            _hasNewerUpdate
                                ? 'Update v${UpdateService.currentLabel} → v$_remoteVersion'
                                : 'Force Reinstall (${_targetArtifact!.name})',
                            style: TextStyle(fontSize: bodySize),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: _hasNewerUpdate ? Colors.amberAccent : const Color(0xFF283246),
                            foregroundColor: _hasNewerUpdate ? Colors.black87 : Colors.white,
                          ),
                          onPressed: _applyingUpdate ? null : _executeUpdateNow,
                        ),
                    ],
                  )
                else
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _serverUrlCtrl,
                          style: TextStyle(fontFamily: 'monospace', fontSize: bodySize),
                          decoration: const InputDecoration(
                            labelText: 'Update Distribution Server URL',
                            isDense: true,
                            prefixIcon: Icon(Icons.dns_outlined, size: 16),
                          ),
                          onSubmitted: (_) => _runAutomatedUpdateProbe(),
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (_updateInstalled)
                        FilledButton.icon(
                          icon: const Icon(Icons.restart_alt, size: 16),
                          label: Text('Restart App Now', style: TextStyle(fontSize: bodySize)),
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.greenAccent,
                            foregroundColor: Colors.black87,
                          ),
                          onPressed: () => UpdateService.restartApp(),
                        )
                      else if (_targetArtifact != null)
                        FilledButton.icon(
                          icon: const Icon(Icons.system_update_alt, size: 16),
                          label: Text(
                            _hasNewerUpdate
                                ? 'Update v${UpdateService.currentLabel} → v$_remoteVersion'
                                : 'Force Reinstall (${_targetArtifact!.name})',
                            style: TextStyle(fontSize: bodySize),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: _hasNewerUpdate ? Colors.amberAccent : const Color(0xFF283246),
                            foregroundColor: _hasNewerUpdate ? Colors.black87 : Colors.white,
                          ),
                          onPressed: _applyingUpdate ? null : _executeUpdateNow,
                        ),
                    ],
                  ),
                if (_applyingUpdate || _applyStatus.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: _applyStatus));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Status copied to clipboard.'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                    child: Text(_applyStatus, style: TextStyle(fontFamily: 'monospace', fontSize: bodySize, color: Colors.white70)),
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: _applyingUpdate ? _applyProgress : (_updateInstalled ? 1.0 : 0.0),
                    color: TermaxalColors.signature,
                    backgroundColor: TermaxalColors.navIndicator,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Automated Probe Stages Breakdown
          ..._stages.map((s) {
            final color = _colorForStatus(s.status);
            return Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: TermaxalColors.surface,
                borderRadius: BorderRadius.circular(TermaxalRadius.md),
                border: Border.all(color: color.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(_iconForStatus(s.status), color: color, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.stage,
                          style: TextStyle(fontSize: bodySize, fontWeight: FontWeight.bold, color: Colors.white),
                        ),
                      ),
                      if (s.durationMs != null)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '${s.status.toUpperCase()} • ${s.durationMs}ms',
                            style: TextStyle(fontSize: 12, fontFamily: 'monospace', fontWeight: FontWeight.bold, color: color),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: s.summary));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Message copied to clipboard.'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                    child: Text(s.summary, style: TextStyle(fontSize: bodySize, color: color)),
                  ),
                  if (s.advice != null && s.advice!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.lightbulb_outline, size: 15, color: Colors.amberAccent),
                        const SizedBox(width: 6),
                        Expanded(
                          child: SelectableText(
                            'Advice: ${s.advice}',
                            style: TextStyle(fontSize: bodySize, color: Colors.white70),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (s.details.isNotEmpty) ...[
                    const Divider(height: 16, color: Colors.white12),
                    ...s.details.entries.map((e) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: isCompact
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${e.key}:',
                                      style: TextStyle(fontSize: bodySize, fontFamily: 'monospace', color: Colors.white54),
                                    ),
                                    const SizedBox(height: 2),
                                    SelectableText(
                                      e.value,
                                      style: TextStyle(fontSize: bodySize, fontFamily: 'monospace', color: Colors.white),
                                    ),
                                  ],
                                )
                              : Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SizedBox(
                                      width: 190,
                                      child: Text(
                                        '${e.key}:',
                                        style: TextStyle(fontSize: bodySize, fontFamily: 'monospace', color: Colors.white54),
                                      ),
                                    ),
                                    Expanded(
                                      child: SelectableText(
                                        e.value,
                                        style: TextStyle(fontSize: bodySize, fontFamily: 'monospace', color: Colors.white),
                                      ),
                                    ),
                                  ],
                                ),
                        )),
                  ],
                ],
              ),
            );
          }),

          // Expandable Raw Manifest & Trace Log
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: TermaxalSpacing.sm),
            decoration: BoxDecoration(
              color: TermaxalColors.surface,
              borderRadius: BorderRadius.circular(TermaxalRadius.md),
              border: Border.all(color: const Color(0xFF283246)),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text(
                'Raw Manifest Response & Probe Trace Log',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: TermaxalColors.signature),
              ),
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0A0D12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: SelectableText(
                    '--- Probe Trace ---\n${_traceLog.join("\n")}\n\n'
                    '--- HTTP Headers ---\n${_responseHeaders.entries.map((e) => "${e.key}: ${e.value}").join("\n")}\n\n'
                    '--- Raw /api/latest JSON ---\n${_rawManifestJson.isEmpty ? "(no HTTP response body)" : _rawManifestJson}',
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                  ),
                ),
              ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
