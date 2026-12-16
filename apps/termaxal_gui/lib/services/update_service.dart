// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

// In-app updater ("download, verify, restart to update").
//
// Trust model — identical to the CLI (crates/termaxal-cli/src/update/manifest.rs):
//  1. The release host signs one manifest (versions, per-platform artifacts,
//     sizes, SHA-256) with an offline Ed25519 key. Only keys in [trustedKeys]
//     are accepted, so the server / GitHub / network are not trusted at all.
//  2. The artifact for *this* OS + CPU + packaging is picked from the verified
//     manifest; nothing outside it is ever downloaded or run.
//  3. The download must match the signed size and SHA-256.
//  4. Never downgrade: the release must be newer (semver, then build number).
//  5. Install per platform: AppImage atomic rename; Windows bundle swapped by
//     a helper after the app exits; macOS .app bundle rename; Android hands the
//     APK to the system installer (which also enforces the signing cert).

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart' as ed;
import 'package:flutter/services.dart' show MethodChannel;

import 'ipc_channel.dart';
import 'ipc_client.dart';

class ArtifactDef {
  final String name;
  final String app;
  final String kind;
  final String os;
  final String arch;
  final int size;
  final String sizeHuman;
  final String sha256;
  final String signature;
  final String url;

  ArtifactDef({
    required this.name,
    this.app = 'termaxal',
    required this.kind,
    this.os = '',
    this.arch = '',
    required this.size,
    required this.sizeHuman,
    required this.sha256,
    this.signature = '',
    required this.url,
  });

  factory ArtifactDef.fromJson(Map<String, dynamic> json) {
    return ArtifactDef(
      name: json['name'] as String? ?? '',
      app: json['app'] as String? ?? 'termaxal',
      kind: json['kind'] as String? ?? '',
      os: json['os'] as String? ?? '',
      arch: json['arch'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      sizeHuman: json['size_human'] as String? ?? '',
      sha256: json['sha256'] as String? ?? '',
      signature: json['signature'] as String? ?? '',
      url: json['url'] as String? ?? '',
    );
  }

  /// Entry of a signature-verified manifest. [signature] records the key id
  /// that vouched for it (display only; verification already happened).
  factory ArtifactDef.fromSigned(Map<String, dynamic> json, {required String keyId, String urlPrefix = '/download/'}) {
    final name = json['name'] as String? ?? '';
    final size = (json['size'] as num?)?.toInt() ?? 0;
    return ArtifactDef(
      name: name,
      kind: json['kind'] as String? ?? '',
      os: json['os'] as String? ?? '',
      arch: json['arch'] as String? ?? '',
      size: size,
      sizeHuman: '${(size / (1024 * 1024)).toStringAsFixed(1)} MB',
      sha256: (json['sha256'] as String? ?? '').toLowerCase(),
      signature: 'ed25519:$keyId',
      url: '$urlPrefix$name',
    );
  }
}

/// A release manifest whose Ed25519 signature has been verified.
class VerifiedRelease {
  final String version;
  final int build;
  final String commit;
  final String channel;
  final int issuedAt;
  final String keyId;
  final List<ArtifactDef> artifacts;
  final String payloadJson;

  VerifiedRelease({
    required this.version,
    required this.build,
    required this.commit,
    required this.channel,
    required this.issuedAt,
    required this.keyId,
    required this.artifacts,
    required this.payloadJson,
  });

  String get label => 'v$version+$build';
}

class UpdateCheckResult {
  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final String channel;
  final ArtifactDef? targetArtifact;
  final String? error;
  final String hostEndpoint;
  final int latencyMs;
  final bool connectionSuccess;
  final VerifiedRelease? release;

  /// Why this install cannot update itself (dev build, unpackaged run …).
  final String? applyBlockedReason;

  UpdateCheckResult({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    required this.channel,
    this.targetArtifact,
    this.error,
    required this.hostEndpoint,
    required this.latencyMs,
    required this.connectionSuccess,
    this.release,
    this.applyBlockedReason,
  });
}

class _HttpStatusError implements Exception {
  final int status;
  _HttpStatusError(this.status);
  @override
  String toString() => 'Server returned HTTP $status';
}

/// Work left for [UpdateService.restartApp] after a verified update is staged.
class _Pending {
  final String kind; // appimage | windows | macos
  final String staged;
  final String target;
  final String? helper;
  _Pending(this.kind, this.staged, this.target, [this.helper]);
}

class UpdateService {
  static const String appVersion = '0.1.18';
  /// Per-build metadata injected by scripts/build_*.sh via --dart-define
  /// (commit count + short SHA). 'dev' / 'unknown' for `flutter run`.
  static const String buildNumber = String.fromEnvironment('TERMAXAL_BUILD', defaultValue: 'dev');
  static const String buildCommit = String.fromEnvironment('TERMAXAL_COMMIT', defaultValue: 'unknown');
  static const String fullVersion = '$appVersion+$buildNumber.$buildCommit';
  static const int defaultPort = 8443;
  static const String githubRepo = 'High-Risk-Org-Space/termaxal';

  /// Release-signing public keys (base64 Ed25519) this build trusts.
  /// Keep in sync with TRUSTED_KEYS in crates/termaxal-cli/src/update/manifest.rs.
  static const List<String> trustedKeys = ['9uVgnoA8yZoWwmshGHwgATM6t1buj9hDelTKDWUNF8k='];
  static const String _sigContext = 'termaxal-update-manifest-v1\n';
  static const MethodChannel _android = MethodChannel('termaxal/updater');

  static _Pending? _pending;

  static int get currentBuild => int.tryParse(buildNumber) ?? 0;

  /// Version with build number, as shown to users: e.g. `0.1.11+75` (`+dev` for
  /// local `flutter run` builds). Same "+build" form as [VerifiedRelease.label].
  static String get currentLabel => '$appVersion+$buildNumber';

  // ---------------------------------------------------------------------------
  // Platform & install detection
  // ---------------------------------------------------------------------------

  static String get platformOs {
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return Platform.operatingSystem;
  }

  static String get platformArch {
    final abi = Abi.current();
    if (abi == Abi.linuxX64 || abi == Abi.windowsX64 || abi == Abi.macosX64 || abi == Abi.androidX64) {
      return 'x86_64';
    }
    if (abi == Abi.linuxArm64 || abi == Abi.windowsArm64 || abi == Abi.macosArm64 || abi == Abi.androidArm64) {
      return 'aarch64';
    }
    return abi.toString();
  }

  static String? get _appImagePath {
    final p = Platform.environment['APPIMAGE'];
    return (p != null && p.isNotEmpty) ? p : null;
  }

  static String get _exeDir => File(Platform.resolvedExecutable).parent.path;

  /// `.app` bundle containing this executable (macOS), or null.
  static String? get _macAppPath {
    final exe = Platform.resolvedExecutable;
    final i = exe.indexOf('.app/Contents/MacOS/');
    return i < 0 ? null : exe.substring(0, i + 4);
  }

  /// Manifest `kind` this installation is updated with.
  static String get installKind {
    if (Platform.isAndroid) return 'apk';
    if (Platform.isLinux) return _appImagePath != null ? 'appimage' : 'unpackaged';
    if (Platform.isWindows) {
      return File('$_exeDir${Platform.pathSeparator}termaxal.exe').existsSync() ? 'bundle' : 'unpackaged';
    }
    if (Platform.isMacOS) return _macAppPath != null ? 'bundle' : 'unpackaged';
    return 'unpackaged';
  }

  /// Null when this install can update itself, else the reason it cannot.
  static String? get applyBlockedReason {
    if (buildNumber == 'dev') {
      return 'Development build (flutter run): install a packaged release to use in-app updates.';
    }
    switch (installKind) {
      case 'unpackaged':
        return Platform.isLinux
            ? 'Not running from the AppImage; only the AppImage self-updates on Linux.'
            : 'This copy is not a packaged Termaxal bundle.';
    }
    return null;
  }

  /// Human-readable install target (for diagnostics).
  static String get installTarget {
    switch (installKind) {
      case 'appimage':
        return _appImagePath!;
      case 'bundle':
        return Platform.isMacOS ? _macAppPath! : _exeDir;
      case 'apk':
        return 'Android package installer';
    }
    return Platform.resolvedExecutable;
  }

  /// Strictly selects the artifact for this OS, CPU and packaging from a
  /// verified manifest. Never falls back to unrelated or mismatched binaries.
  static ArtifactDef? selectPlatformArtifact(List<ArtifactDef> artifacts) {
    final os = platformOs, arch = platformArch, kind = installKind;
    for (final a in artifacts) {
      if (a.os == os && a.arch == arch && a.kind == kind && a.name.toLowerCase().startsWith('termaxal')) {
        return a;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Signed manifest verification
  // ---------------------------------------------------------------------------

  static String keyIdOf(List<int> publicKey) =>
      hash.sha256.convert(publicKey).bytes.sublist(0, 8).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static bool _isSafeName(String n) =>
      n.isNotEmpty && !n.startsWith('.') && !RegExp(r'[/\\:\x00]').hasMatch(n);

  /// Verifies `{payload, key_id, signature}` against [keys] (default: [trustedKeys]).
  static Future<VerifiedRelease> verifySignedManifest(
    Map<String, dynamic> signed, {
    List<String>? keys,
    String urlPrefix = '/download/',
  }) async {
    final keyId = (signed['key_id'] as String? ?? '').trim().toLowerCase();
    List<int>? pub;
    for (final k in keys ?? trustedKeys) {
      final bytes = base64.decode(k);
      if (keyIdOf(bytes) == keyId) pub = bytes;
    }
    if (pub == null) {
      throw Exception('Release manifest is signed by key "$keyId", which this build does not trust.');
    }
    final payload = base64.decode((signed['payload'] as String? ?? '').trim());
    final sig = base64.decode((signed['signature'] as String? ?? '').trim());
    if (sig.length != 64) throw Exception('Malformed manifest signature.');

    final ok = await ed.Ed25519().verify(
      [...utf8.encode(_sigContext), ...payload],
      signature: ed.Signature(sig, publicKey: ed.SimplePublicKey(pub, type: ed.KeyPairType.ed25519)),
    );
    if (!ok) throw Exception('Release manifest signature verification FAILED (tampered or forged).');

    final text = utf8.decode(payload);
    final m = jsonDecode(text) as Map<String, dynamic>;
    if (m['schema'] != 1) throw Exception('Unsupported manifest schema ${m['schema']}.');
    if (m['product'] != 'termaxal') throw Exception('Manifest is not for Termaxal.');
    final arts = <ArtifactDef>[];
    for (final a in (m['artifacts'] as List<dynamic>? ?? [])) {
      final art = ArtifactDef.fromSigned(a as Map<String, dynamic>, keyId: keyId, urlPrefix: urlPrefix);
      if (!_isSafeName(art.name) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(art.sha256)) {
        throw Exception('Manifest lists a malformed artifact "${art.name}".');
      }
      arts.add(art);
    }
    return VerifiedRelease(
      version: (m['version'] as String? ?? '').replaceFirst(RegExp(r'^[vV]'), ''),
      build: (m['build'] as num?)?.toInt() ?? 0,
      commit: m['commit'] as String? ?? '',
      channel: m['channel'] as String? ?? '',
      issuedAt: (m['issued_at'] as num?)?.toInt() ?? 0,
      keyId: keyId,
      artifacts: arts,
      payloadJson: text,
    );
  }

  /// Release vs running build: semver first, then build number. >0 = newer.
  static int compareRelease(String version, int build, String curVersion, int curBuild) {
    if (isNewer(version, curVersion)) return 1;
    if (isNewer(curVersion, version)) return -1;
    return build.compareTo(curBuild);
  }

  /// Evaluates whether [latest] is strictly newer than [current] following SemVer rules
  static bool isNewer(String latest, String current) {
    String clean(String v) => v.trim().replaceAll(RegExp(r'^[vV]'), '');

    final lClean = clean(latest);
    final cClean = clean(current);
    if (lClean == cClean) return false;

    final lParts = lClean.split('-');
    final cParts = cClean.split('-');

    final lNums = lParts[0].split('.').map((p) => int.tryParse(p) ?? 0).toList();
    final cNums = cParts[0].split('.').map((p) => int.tryParse(p) ?? 0).toList();

    while (lNums.length < 3) {
      lNums.add(0);
    }
    while (cNums.length < 3) {
      cNums.add(0);
    }

    for (int i = 0; i < 3; i++) {
      if (lNums[i] > cNums[i]) return true;
      if (lNums[i] < cNums[i]) return false;
    }

    // Main major.minor.patch are equal, check pre-release
    // Note: 0.1.0 (no pre-release) > 0.1.0-pre6
    final lHasPre = lParts.length > 1;
    final cHasPre = cParts.length > 1;

    if (!lHasPre && cHasPre) return true; // Stable release is newer than pre-release
    if (lHasPre && !cHasPre) return false; // Pre-release is older than stable

    if (lHasPre && cHasPre) {
      final lPre = lParts.sublist(1).join('-');
      final cPre = cParts.sublist(1).join('-');
      return _comparePreRelease(lPre, cPre) > 0;
    }

    return false;
  }

  static int _comparePreRelease(String a, String b) {
    final numRegex = RegExp(r'(\d+)$');
    final matchA = numRegex.firstMatch(a);
    final matchB = numRegex.firstMatch(b);
    if (matchA != null && matchB != null) {
      final baseA = a.substring(0, matchA.start);
      final baseB = b.substring(0, matchB.start);
      if (baseA == baseB) {
        final valA = int.tryParse(matchA.group(1)!) ?? 0;
        final valB = int.tryParse(matchB.group(1)!) ?? 0;
        return valA.compareTo(valB);
      }
    }
    return a.compareTo(b);
  }

  static String? _cachedServerUrl;

  static File _getConfigFile() {
    if (Platform.isAndroid) {
      return File('${Directory.systemTemp.path}/termaxal_update_config.json');
    }
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    return File('$home/.config/termaxal/update_config.json');
  }

  static Map<String, dynamic> _readConfig() {
    try {
      final f = _getConfigFile();
      if (f.existsSync()) return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {}
    return {};
  }

  /// Bearer token for a release server started with `--token`
  /// (TERMAXAL_RELEASE_TOKEN, or "token" in update_config.json).
  static String? get releaseToken {
    final env = Platform.environment['TERMAXAL_RELEASE_TOKEN'];
    if (env != null && env.trim().isNotEmpty) return env.trim();
    final t = _readConfig()['token'] as String?;
    return (t != null && t.trim().isNotEmpty) ? t.trim() : null;
  }

  static void _authorize(HttpClientRequest req) {
    final t = releaseToken;
    if (t != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $t');
  }

  static String getServerUrl() {
    final env = Platform.environment['TERMAXAL_UPDATE_URL'];
    if (env != null && env.isNotEmpty) {
      return env.trim().replaceAll(RegExp(r'/+$'), '');
    }

    if (_cachedServerUrl != null && _cachedServerUrl!.isNotEmpty) {
      return _cachedServerUrl!;
    }

    final saved = _readConfig()['server_url'] as String?;
    if (saved != null && saved.isNotEmpty) {
      final cleaned = saved.trim().replaceAll(RegExp(r'/+$'), '');
      _cachedServerUrl = cleaned;
      return cleaned;
    }

    return 'http://127.0.0.1:$defaultPort';
  }

  static void saveServerUrl(String url) {
    final cleaned = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (cleaned.isNotEmpty) {
      _cachedServerUrl = cleaned;
    }
    try {
      final f = _getConfigFile();
      f.parent.createSync(recursive: true);
      final cfg = _readConfig()..['server_url'] = cleaned;
      f.writeAsStringSync(jsonEncode(cfg));
    } catch (_) {}
  }

  /// Automatically probe localhost, Tailscale MagicDNS, Tailnet peers, and LAN gateways
  /// for a running Termaxal release server in parallel with fast timeouts.
  /// Internal step of [checkForUpdates]; [exclude] is the server already tried.
  static Future<String?> _discoverServer({String? exclude}) async {
    final candidateUrls = <String>{};

    // 1. Configured or cached URL
    final env = Platform.environment['TERMAXAL_UPDATE_URL'];
    if (env != null && env.isNotEmpty) {
      candidateUrls.add(env.trim().replaceAll(RegExp(r'/+$'), ''));
    }

    try {
      final f = _getConfigFile();
      if (f.existsSync()) {
        final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final saved = data['server_url'] as String?;
        if (saved != null && saved.isNotEmpty && saved != 'http://127.0.0.1:$defaultPort') {
          candidateUrls.add(saved.trim().replaceAll(RegExp(r'/+$'), ''));
        }
      }
    } catch (_) {}

    // 2. Known primary Tailnet / Tailscale Serve endpoints
    const knownTailnetHosts = [
      'auto-ubuntu-server.tail718860.ts.net',
      'auto-ubuntu-server',
      'termaxal-dist',
    ];
    for (final host in knownTailnetHosts) {
      candidateUrls.add('https://$host:8444');
      candidateUrls.add('http://$host:8444');
      candidateUrls.add('http://$host:8443');
      candidateUrls.add('http://$host:8001');
    }

    // 3. Tailscale CLI peer discovery (if tailscale CLI is available on client)
    try {
      final tsRes = await Process.run('tailscale', ['status', '--json']);
      if (tsRes.exitCode == 0 && tsRes.stdout is String) {
        final data = jsonDecode(tsRes.stdout as String) as Map<String, dynamic>;

        // Self node
        final selfNode = data['Self'] as Map<String, dynamic>?;
        if (selfNode != null) {
          final dns = (selfNode['DNSName'] as String? ?? '').replaceAll(RegExp(r'\.+$'), '');
          final host = selfNode['HostName'] as String?;
          final ips = (selfNode['TailscaleIPs'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [];
          for (final d in [dns, host, ...ips]) {
            if (d != null && d.isNotEmpty) {
              candidateUrls.add('https://$d:8444');
              candidateUrls.add('http://$d:8444');
              candidateUrls.add('http://$d:8443');
              candidateUrls.add('http://$d:8001');
            }
          }
        }

        // Peers on the Tailnet
        final peers = data['Peer'] as Map<String, dynamic>?;
        if (peers != null) {
          for (final p in peers.values) {
            if (p is Map<String, dynamic>) {
              final dns = (p['DNSName'] as String? ?? '').replaceAll(RegExp(r'\.+$'), '');
              final host = p['HostName'] as String?;
              final ips = (p['TailscaleIPs'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [];
              for (final d in [dns, host, ...ips]) {
                if (d != null && d.isNotEmpty) {
                  candidateUrls.add('https://$d:8444');
                  candidateUrls.add('http://$d:8444');
                  candidateUrls.add('http://$d:8443');
                  candidateUrls.add('http://$d:8001');
                }
              }
            }
          }
        }
      }
    } catch (_) {}

    // 4. Local network interfaces (Tailscale virtual NICs & LAN gateway)
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          final raw = addr.rawAddress;
          // Tailscale 100.64.0.0/10
          if (raw.length == 4 && raw[0] == 100 && raw[1] >= 64 && raw[1] <= 127) {
            candidateUrls.add('https://$ip:8444');
            candidateUrls.add('http://$ip:8444');
            candidateUrls.add('http://$ip:8443');
            candidateUrls.add('http://$ip:8001');
          } else if (raw.length == 4 && (raw[0] == 192 || raw[0] == 10 || (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31))) {
            final subnetPrefix = '${raw[0]}.${raw[1]}.${raw[2]}';
            candidateUrls.add('http://$subnetPrefix.1:8443');
            candidateUrls.add('http://$subnetPrefix.1:8444');
          }
        }
      }
    } catch (_) {}

    // 5. Localhost / loopback fallbacks
    candidateUrls.add('http://127.0.0.1:8444');
    candidateUrls.add('http://127.0.0.1:8443');
    candidateUrls.add('http://127.0.0.1:8001');
    candidateUrls.add('http://localhost:8443');

    candidateUrls.remove(exclude);

    // 6. Fast parallel probing with first-response resolution
    final completer = Completer<String?>();
    int pending = candidateUrls.length;

    for (final candidate in candidateUrls) {
      () async {
        try {
          final client = HttpClient()
            ..connectionTimeout = const Duration(milliseconds: 1800)
            ..badCertificateCallback = (cert, host, port) => true;
          final uri = Uri.parse('$candidate/api/latest');
          final req = await client.getUrl(uri);
          _authorize(req);
          final res = await req.close();
          if (res.statusCode == 200 && !completer.isCompleted) {
            final body = await res.transform(utf8.decoder).join();
            if (body.contains('"signed_manifest"') || body.contains('"version"')) {
              if (!completer.isCompleted) {
                completer.complete(candidate);
              }
              return;
            }
          }
        } catch (_) {}
        pending--;
        if (pending <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }();
    }

    return await completer.future.timeout(
      const Duration(milliseconds: 3200),
      onTimeout: () => null,
    );
  }

  /// GET `<baseUrl>/api/latest` and verify its `signed_manifest`.
  static Future<VerifiedRelease> fetchVerifiedRelease(String baseUrl) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    // Integrity comes from the manifest signature, not TLS; a Tailnet peer
    // addressed by IP has no matching cert. Only relax TLS when no token is sent.
    if (releaseToken == null) client.badCertificateCallback = (cert, host, port) => true;
    try {
      final (code, body) = await _get(client, '$baseUrl/api/latest');
      if (code == 401) {
        throw Exception('Server requires a release token (set TERMAXAL_RELEASE_TOKEN or "token" in update_config.json).');
      }
      if (code != 200) throw _HttpStatusError(code);
      final map = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      var signed = map['signed_manifest'];
      if (signed is! Map<String, dynamic>) {
        // Release server predating signed updates: it still serves every
        // dist/ file under /download/, including the signed manifest.
        final (c1, payload) = await _get(client, '$baseUrl/download/manifest.json');
        final (c2, sig) = await _get(client, '$baseUrl/download/manifest.sig');
        if (c1 != 200 || c2 != 200) {
          throw Exception('$baseUrl serves no signed manifest yet (no signed release published there).');
        }
        final s = jsonDecode(utf8.decode(sig)) as Map<String, dynamic>;
        signed = {'payload': base64.encode(payload), 'key_id': s['key_id'], 'signature': s['signature']};
      }
      return await verifySignedManifest(signed);
    } finally {
      client.close(force: true);
    }
  }

  static Future<(int, List<int>)> _get(HttpClient client, String url) async {
    final req = await client.getUrl(Uri.parse(url));
    _authorize(req);
    final res = await req.close();
    final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    return (res.statusCode, bytes);
  }

  /// Newest private GitHub release carrying a signed manifest (desktop, via `gh`).
  static Future<(String, VerifiedRelease)> fetchVerifiedReleaseFromGitHub() async {
    final listRes = await Process.run('gh', ['release', 'list', '--json', 'tagName', '--limit', '30', '-R', githubRepo]);
    if (listRes.exitCode != 0) throw Exception('gh release list failed: ${listRes.stderr}');
    final tags = (jsonDecode(listRes.stdout as String) as List<dynamic>)
        .map((r) => (r as Map<String, dynamic>)['tagName'] as String? ?? '')
        .where((t) => t.isNotEmpty)
        .toList()
      ..sort((a, b) => isNewer(a, b) ? -1 : (isNewer(b, a) ? 1 : 0));
    final tmp = await Directory.systemTemp.createTemp('termaxal-manifest');
    try {
      for (final tag in tags.take(5)) {
        final dl = await Process.run('gh', [
          'release', 'download', tag, '-p', 'manifest.json', '-p', 'manifest.sig',
          '-D', tmp.path, '--clobber', '-R', githubRepo,
        ]);
        final mf = File('${tmp.path}/manifest.json'), sf = File('${tmp.path}/manifest.sig');
        if (dl.exitCode != 0 || !mf.existsSync() || !sf.existsSync()) continue;
        final sig = jsonDecode(sf.readAsStringSync()) as Map<String, dynamic>;
        final rel = await verifySignedManifest({
          'payload': base64.encode(mf.readAsBytesSync()),
          'key_id': sig['key_id'],
          'signature': sig['signature'],
        }, urlPrefix: 'gh://$tag/');
        return (tag, rel);
      }
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
    throw Exception('No GitHub release of $githubRepo carries a signed manifest yet.');
  }

  static UpdateCheckResult _resultFor(VerifiedRelease rel, String endpoint, int latency) {
    final target = selectPlatformArtifact(rel.artifacts);
    final newer = compareRelease(rel.version, rel.build, appVersion, currentBuild) > 0;
    return UpdateCheckResult(
      hasUpdate: target != null && newer,
      currentVersion: currentLabel,
      latestVersion: '${rel.version}+${rel.build}',
      channel: rel.channel,
      targetArtifact: target,
      hostEndpoint: endpoint,
      latencyMs: latency,
      connectionSuccess: true,
      release: rel,
      applyBlockedReason: applyBlockedReason,
    );
  }

  static bool _isTrustFailure(Object e) =>
      e.toString().contains('signature verification FAILED') || e.toString().contains('does not trust');

  /// The whole update check: the configured server first, then automatic
  /// discovery across Tailnet / LAN / localhost when it is unreachable, then
  /// the private GitHub release. Every source must deliver a manifest that
  /// verifies against [trustedKeys].
  static Future<UpdateCheckResult> checkForUpdates({String? customServerUrl}) async {
    final custom = customServerUrl?.trim().replaceAll(RegExp(r'/+$'), '');
    final preferred = (custom != null && custom.isNotEmpty) ? custom : getServerUrl();
    final sw = Stopwatch()..start();
    final errors = <String>[];

    UpdateCheckResult failed(String endpoint, Object error) => UpdateCheckResult(
          hasUpdate: false,
          currentVersion: currentLabel,
          latestVersion: currentLabel,
          channel: '',
          error: error.toString(),
          hostEndpoint: endpoint,
          latencyMs: sw.elapsedMilliseconds,
          connectionSuccess: false,
          applyBlockedReason: applyBlockedReason,
        );

    Future<UpdateCheckResult?> tryServer(String url) async {
      try {
        final rel = await fetchVerifiedRelease(url);
        if (url != preferred) saveServerUrl(url);
        return _resultFor(rel, url, sw.elapsedMilliseconds);
      } on _HttpStatusError catch (e) {
        return failed(url, e); // the server answered: report it as is
      } catch (e) {
        // A bad signature is an attack or misconfiguration: never fall back.
        if (_isTrustFailure(e)) return failed(url, e);
        errors.add('$url: $e');
        return null;
      }
    }

    final direct = await tryServer(preferred);
    if (direct != null) return direct;

    final discovered = await _discoverServer(exclude: preferred);
    if (discovered != null) {
      final r = await tryServer(discovered);
      if (r != null) return r;
    } else {
      errors.add('Auto-discovery: no release server answered on Tailnet / LAN / localhost');
    }

    // Fallback: the private GitHub release via the user's authenticated gh CLI (desktop).
    if (!Platform.isAndroid) {
      try {
        final (tag, rel) = await fetchVerifiedReleaseFromGitHub();
        return _resultFor(rel, 'GitHub $githubRepo $tag (via gh)', sw.elapsedMilliseconds);
      } catch (e) {
        if (_isTrustFailure(e)) return failed('GitHub $githubRepo', e);
        errors.add('GitHub: $e');
      }
    }
    return failed(preferred, errors.join('\n'));
  }

  // ---------------------------------------------------------------------------
  // Download, verify, stage
  // ---------------------------------------------------------------------------

  static Future<Directory> _updatesDir() async {
    String path;
    if (Platform.isAndroid) {
      path = await _android.invokeMethod<String>('updatesDir') ?? '${Directory.systemTemp.path}/updates';
    } else if (Platform.isWindows) {
      final base = Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
      path = '$base\\Termaxal\\updates';
    } else if (Platform.isMacOS) {
      path = '${Platform.environment['HOME']}/Library/Caches/Termaxal/updates';
    } else {
      path = '${Directory.systemTemp.path}/termaxal-updates';
    }
    return Directory(path).create(recursive: true);
  }

  /// Size + SHA-256 of [file] must equal the signed manifest entry.
  static Future<void> verifyDownload(File file, ArtifactDef artifact) async {
    final len = await file.length();
    if (len != artifact.size) {
      throw Exception('Size mismatch for ${artifact.name}: expected ${artifact.size} bytes, got $len.');
    }
    final digest = (await hash.sha256.bind(file.openRead()).first).toString();
    if (digest != artifact.sha256.toLowerCase()) {
      throw Exception('SHA-256 mismatch! Expected ${artifact.sha256}, got $digest.');
    }
    // Cheap format sanity check on top of the hash.
    final raf = await file.open();
    final h = await raf.read(4);
    await raf.close();
    bool isZip() => h.length >= 4 && h[0] == 0x50 && h[1] == 0x4B && h[2] == 0x03 && h[3] == 0x04;
    final ok = switch (artifact.kind) {
      'appimage' => h.length >= 4 && h[0] == 0x7F && h[1] == 0x45 && h[2] == 0x4C && h[3] == 0x46,
      'apk' => isZip(),
      'bundle' => artifact.name.endsWith('.zip') ? isZip() : (h.length >= 2 && h[0] == 0x1F && h[1] == 0x8B),
      _ => true,
    };
    if (!ok) throw Exception('${artifact.name} does not have the expected ${artifact.kind} file format.');
  }

  /// Downloads, verifies and stages the update. Afterwards the UI offers
  /// "Restart" ([restartApp]); on Android the system installer opens instead.
  static Future<void> applyUpdate({
    required ArtifactDef artifact,
    String? customServerUrl,
    required void Function(double progress, String statusText) onProgress,
  }) async {
    final blocked = applyBlockedReason;
    if (blocked != null) throw Exception(blocked);
    if (artifact.os != platformOs || artifact.arch != platformArch || artifact.kind != installKind) {
      throw Exception('${artifact.name} (${artifact.os}/${artifact.arch}/${artifact.kind}) does not match this '
          'install ($platformOs/$platformArch/$installKind).');
    }
    if (!artifact.signature.startsWith('ed25519:')) {
      throw Exception('Refusing ${artifact.name}: it does not come from a signature-verified manifest.');
    }

    // Download next to the AppImage (same filesystem → atomic rename), else into the updates cache.
    final updates = await _updatesDir();
    final File dest = installKind == 'appimage'
        ? File('${File(_appImagePath!).parent.path}/.${artifact.name}.download')
        : File('${updates.path}${Platform.pathSeparator}${artifact.name}');
    final File ckptFile = File('${dest.path}.ckpt');

    // Full-download checkpoint: if the file is already present at the exact
    // signed size and passes SHA-256 verification, skip downloading.
    bool alreadyVerified = false;
    if (dest.existsSync() && artifact.size > 0 && dest.lengthSync() == artifact.size) {
      onProgress(0.92, 'Found cached download; verifying SHA-256...');
      try {
        await verifyDownload(dest, artifact);
        alreadyVerified = true;
        onProgress(0.95, 'Resumed from verified full download. Installing...');
      } catch (_) {
        try {
          dest.deleteSync();
        } catch (_) {}
        try {
          if (ckptFile.existsSync()) ckptFile.deleteSync();
        } catch (_) {}
      }
    }

    if (!alreadyVerified) {
      await _download(artifact, customServerUrl, dest, ckptFile, onProgress);
      onProgress(0.92, 'Verifying SHA-256 against the signed manifest...');
      try {
        await verifyDownload(dest, artifact);
      } catch (_) {
        // Verification failed on a completed download: discard corrupted cache.
        try {
          if (dest.existsSync()) dest.deleteSync();
        } catch (_) {}
        try {
          if (ckptFile.existsSync()) ckptFile.deleteSync();
        } catch (_) {}
        rethrow;
      }
      onProgress(0.95, 'Verified. Installing...');
    }

    await _stage(dest, artifact, updates, onProgress);
    try {
      if (ckptFile.existsSync()) ckptFile.deleteSync();
    } catch (_) {}
  }

  static Future<void> _download(
    ArtifactDef artifact,
    String? customServerUrl,
    File dest,
    File ckptFile,
    void Function(double, String) onProgress,
  ) async {
    if (artifact.url.startsWith('gh://')) {
      final rest = artifact.url.substring(5);
      final slash = rest.indexOf('/');
      final tag = rest.substring(0, slash);
      onProgress(0.2, 'Downloading via authenticated GitHub CLI...');
      final r = await Process.run('gh', [
        'release', 'download', tag, '-p', artifact.name, '-O', dest.path, '--clobber', '-R', githubRepo,
      ]);
      if (r.exitCode != 0) throw Exception('gh download failed: ${r.stderr}');
      return;
    }

    String baseUrl = customServerUrl?.trim().replaceAll(RegExp(r'/+$'), '') ?? getServerUrl();
    // On Android, 127.0.0.1 is the phone itself; prefer the last discovered
    // Tailnet/LAN server if available, or discover one on the fly.
    if (Platform.isAndroid &&
        (baseUrl.isEmpty || baseUrl.contains('127.0.0.1') || baseUrl.contains('localhost'))) {
      if (_cachedServerUrl != null &&
          !_cachedServerUrl!.contains('127.0.0.1') &&
          !_cachedServerUrl!.contains('localhost')) {
        baseUrl = _cachedServerUrl!;
      } else {
        final discovered = await _discoverServer(exclude: baseUrl);
        if (discovered != null) {
          baseUrl = discovered;
          saveServerUrl(discovered);
        }
      }
    }

    final total = artifact.size;
    int offset = 0;
    final ckptMatches = ckptFile.existsSync() &&
        ckptFile.readAsStringSync().trim().toLowerCase() == artifact.sha256.toLowerCase();
    if (ckptMatches && dest.existsSync()) {
      final existingLen = dest.lengthSync();
      if (existingLen > 0 && existingLen < total) {
        offset = existingLen;
      } else if (existingLen > total) {
        dest.deleteSync();
      }
    } else if (dest.existsSync()) {
      dest.deleteSync();
    }
    try {
      ckptFile.writeAsStringSync(artifact.sha256.toLowerCase());
    } catch (_) {}

    onProgress(
      total > 0 ? (offset / total).clamp(0.0, 1.0) * 0.9 : 0.05,
      offset > 0
          ? 'Resuming from ${(offset / 1048576).toStringAsFixed(1)} MB ($baseUrl)...'
          : 'Connecting to release server ($baseUrl)...',
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(Uri.parse('$baseUrl/download/${Uri.encodeComponent(artifact.name)}'));
      _authorize(req);
      if (offset > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      }
      final res = await req.close();
      final bool resuming = res.statusCode == HttpStatus.partialContent && offset > 0;
      if (!resuming && res.statusCode != HttpStatus.ok) {
        throw Exception('Server returned HTTP ${res.statusCode} during download');
      }
      if (!resuming) {
        offset = 0;
      }

      final sink = dest.openWrite(mode: resuming ? FileMode.append : FileMode.write);
      int received = offset;
      try {
        await for (final chunk in res) {
          received += chunk.length;
          if (received > total) throw Exception('Server sent more data than the signed size.');
          sink.add(chunk);
          if (total > 0) {
            final pct = (received / total).clamp(0.0, 1.0) * 0.9;
            onProgress(
              pct,
              '${resuming ? "Resuming" : "Downloading"}: ${(received / 1048576).toStringAsFixed(1)} / '
              '${(total / 1048576).toStringAsFixed(1)} MB (${(received * 100 ~/ total)}%)',
            );
          }
        }
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _stage(File file, ArtifactDef artifact, Directory updates, void Function(double, String) onProgress) async {
    switch (installKind) {
      case 'appimage':
        final target = _appImagePath!;
        await Process.run('chmod', ['755', file.path]);
        // rename(2) is atomic; the running AppImage keeps its old inode.
        file.renameSync(target);
        _pending = _Pending('appimage', target, target);
        onProgress(1.0, 'Verified update installed. Restart to run it.');
        return;

      case 'apk':
        final r = await _android.invokeMethod<String>('installApk', {'path': file.path});
        if (r == 'needs-permission') {
          throw Exception('Allow "Install unknown apps" for Termaxal in the screen that just opened, then press Update again.');
        }
        _pending = _Pending('apk', file.path, file.path);
        onProgress(1.0, 'Verified APK handed to the Android installer. Confirm the update there.');
        return;

      case 'bundle':
        final staged = Directory('${updates.path}${Platform.pathSeparator}staged');
        if (staged.existsSync()) staged.deleteSync(recursive: true);
        staged.createSync(recursive: true);
        onProgress(0.97, 'Extracting verified bundle...');
        await _extract(file, staged);
        file.deleteSync();
        if (Platform.isWindows) {
          final gui = File('${staged.path}\\${File(Platform.resolvedExecutable).uri.pathSegments.last}');
          final cli = File('${staged.path}\\termaxal.exe');
          if (!gui.existsSync() || !cli.existsSync()) {
            throw Exception('Bundle is missing ${gui.uri.pathSegments.last} or termaxal.exe; not applying.');
          }
          // The swap helper runs from outside both the staged and the install dir.
          final helper = '${updates.path}\\termaxal-updater.exe';
          cli.copySync(helper);
          _pending = _Pending('windows', staged.path, _exeDir, helper);
        } else {
          final apps = staged.listSync().whereType<Directory>().where((d) => d.path.endsWith('.app')).toList();
          if (apps.length != 1) throw Exception('Bundle must contain exactly one .app; not applying.');
          _pending = _Pending('macos', apps.single.path, _macAppPath!);
        }
        onProgress(1.0, 'Verified update staged. Restart to finish installing.');
        return;
    }
    throw Exception('Unsupported install kind $installKind');
  }

  static Future<void> _extract(File archive, Directory into) async {
    ProcessResult r;
    if (Platform.isWindows) {
      // bsdtar ships with Windows 10 1803+ and reads zip; it refuses absolute/.. paths.
      final tar = '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\tar.exe';
      r = File(tar).existsSync()
          ? await Process.run(tar, ['-xf', archive.path, '-C', into.path])
          : await Process.run('powershell.exe', [
              '-NoProfile', '-NonInteractive', '-Command',
              'Expand-Archive -LiteralPath \$args[0] -DestinationPath \$args[1] -Force',
              archive.path, into.path,
            ]);
    } else {
      r = await Process.run('/usr/bin/tar', ['-xzf', archive.path, '-C', into.path]);
    }
    if (r.exitCode != 0) throw Exception('Extracting ${archive.path} failed: ${r.stderr}');
  }

  /// Finishes a staged update and restarts into the new version. On desktop the
  /// daemon ships in the same bundle, so it is stopped too and the new app starts
  /// the new daemon (open shells end; tmux sessions live on in tmux).
  static Future<void> restartApp() async {
    final p = _pending;
    if (!Platform.isAndroid) await stopDaemon();
    if (Platform.isAndroid) {
      // Android restarts the app itself after the installer finishes; re-open
      // the installer in case it was dismissed.
      if (p != null && p.kind == 'apk') {
        await _android.invokeMethod<String>('installApk', {'path': p.staged});
      }
      return;
    }
    if (p != null && p.kind == 'windows') {
      await Process.start(
        p.helper!,
        [
          'update', '--apply-staged', p.staged, '--install-dir', p.target,
          '--wait-pid', '$pid', '--relaunch', File(Platform.resolvedExecutable).uri.pathSegments.last,
        ],
        mode: ProcessStartMode.detached,
      );
      exit(0);
    }
    if (p != null && p.kind == 'macos') {
      // A running .app can be renamed (inodes stay valid), like Sparkle does.
      final old = Directory('${p.target}.old-update');
      if (old.existsSync()) old.deleteSync(recursive: true);
      Directory(p.target).renameSync(old.path);
      try {
        Directory(p.staged).renameSync(p.target);
      } catch (e) {
        old.renameSync(p.target);
        rethrow;
      }
      await Process.start('/usr/bin/open', ['-n', p.target], mode: ProcessStartMode.detached);
      exit(0);
    }

    final isAppImage = Platform.environment.containsKey('APPIMAGE');
    final targetPath = isAppImage
        ? Platform.environment['APPIMAGE']!
        : Platform.resolvedExecutable;

    await Process.start(targetPath, [], mode: ProcessStartMode.detached);
    exit(0);
  }

  /// Asks the running daemon to exit and waits (up to [timeout]) until it has.
  /// Never starts one: talks to the socket directly instead of [TermaxalClient].
  static Future<void> stopDaemon({String? socketPath, Duration timeout = const Duration(seconds: 5)}) async {
    final path = socketPath ?? TermaxalClient.defaultSocketPath();
    IpcChannel channel;
    try {
      channel = await IpcChannel.connect(path).timeout(const Duration(seconds: 3));
    } catch (_) {
      return; // not running
    }
    // The connection closes when the daemon process exits.
    final closed = Completer<void>();
    channel.stream.listen((_) {}, onDone: () {
      if (!closed.isCompleted) closed.complete();
    }, onError: (_) {
      if (!closed.isCompleted) closed.complete();
    });
    try {
      channel.write('${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'daemon.shutdown', 'params': {}})}\n');
      await closed.future.timeout(timeout);
    } catch (_) {}
    channel.destroy();
    // Unix: also wait for the socket to stop accepting, so the new app can't
    // reach the old daemon while it is still going away.
    if (!Platform.isWindows && path.isNotEmpty) {
      final end = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(end)) {
        try {
          final probe = await IpcChannel.connect(path);
          probe.destroy();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } catch (_) {
          break;
        }
      }
    }
  }

  /// Removes what the previous update left behind (call once at startup).
  static void cleanupPreviousUpdate() {
    try {
      if (Platform.isWindows && installKind == 'bundle') {
        for (final f in Directory(_exeDir).listSync(recursive: true).whereType<File>()) {
          if (f.path.endsWith('.old-update')) {
            try {
              f.deleteSync();
            } catch (_) {} // still in use (e.g. the daemon): next time
          }
        }
      } else if (Platform.isMacOS && _macAppPath != null) {
        final old = Directory('$_macAppPath.old-update');
        if (old.existsSync()) old.deleteSync(recursive: true);
      }
    } catch (_) {}
  }

  /// Computes the SHA-256 hex digest of a local file.
  static Future<String?> computeFileSha256(String filePath) async {
    try {
      return (await hash.sha256.bind(File(filePath).openRead()).first).toString();
    } catch (_) {
      return null;
    }
  }
}
