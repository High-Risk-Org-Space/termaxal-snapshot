// Data models matching Termaxal core protocol.

enum TunnelKind { local, remote, dynamic }

TunnelKind parseTunnelKind(String s) {
  switch (s.toLowerCase()) {
    case 'remote':
    case 'r':
      return TunnelKind.remote;
    case 'dynamic':
    case 'd':
      return TunnelKind.dynamic;
    case 'local':
    case 'l':
    default:
      return TunnelKind.local;
  }
}

class SessionInfo {
  final String host;
  final bool connected;
  final int channelsOpened;

  SessionInfo({
    required this.host,
    required this.connected,
    required this.channelsOpened,
  });

  factory SessionInfo.fromJson(Map<String, dynamic> json) {
    return SessionInfo(
      host: json['host'] as String? ?? '',
      connected: json['connected'] as bool? ?? false,
      channelsOpened: json['channels_opened'] as int? ?? 0,
    );
  }
}

class DaemonStatus {
  final String version;
  /// Exact daemon build, e.g. `0.1.11+85.ed30c60`; empty for daemons older than
  /// the field.
  final String build;
  final int pid;
  final int uptimeSecs;
  final String socket;
  final int tunnels;
  final List<SessionInfo> sessions;

  DaemonStatus({
    required this.version,
    this.build = '',
    required this.pid,
    required this.uptimeSecs,
    required this.socket,
    required this.tunnels,
    required this.sessions,
  });

  factory DaemonStatus.fromJson(Map<String, dynamic> json) {
    final list = (json['sessions'] as List<dynamic>?) ?? [];
    return DaemonStatus(
      version: json['version'] as String? ?? '0.1.0',
      build: json['build'] as String? ?? '',
      pid: json['pid'] as int? ?? 0,
      uptimeSecs: json['uptime_secs'] as int? ?? 0,
      socket: json['socket'] as String? ?? '',
      tunnels: json['tunnels'] as int? ?? 0,
      sessions: list.map((e) => SessionInfo.fromJson(e as Map<String, dynamic>)).toList(),
    );
  }
}

class TunnelInfo {
  final int id;
  final TunnelKind kind;
  final String host;
  final String alias;
  final String remoteHost;
  final int remotePort;
  final String bind;
  final int localPort;
  final bool portReassigned;
  final int leases;
  final int persistentLeases;
  final int activeConnections;
  final int totalConnections;
  final int failedConnections;
  final int bytesUp;
  final int bytesDown;
  final int createdAt;
  final String? lastError;

  TunnelInfo({
    required this.id,
    required this.kind,
    required this.host,
    required this.alias,
    required this.remoteHost,
    required this.remotePort,
    required this.bind,
    required this.localPort,
    required this.portReassigned,
    required this.leases,
    required this.persistentLeases,
    required this.activeConnections,
    required this.totalConnections,
    required this.failedConnections,
    required this.bytesUp,
    required this.bytesDown,
    required this.createdAt,
    this.lastError,
  });

  factory TunnelInfo.fromJson(Map<String, dynamic> json) {
    return TunnelInfo(
      id: json['id'] as int? ?? 0,
      kind: parseTunnelKind(json['kind'] as String? ?? 'local'),
      host: json['host'] as String? ?? '',
      alias: json['alias'] as String? ?? '',
      remoteHost: json['remote_host'] as String? ?? 'localhost',
      remotePort: json['remote_port'] as int? ?? 0,
      bind: json['bind'] as String? ?? '127.0.0.1',
      localPort: json['local_port'] as int? ?? 0,
      portReassigned: json['port_reassigned'] as bool? ?? false,
      leases: json['leases'] as int? ?? 0,
      persistentLeases: json['persistent_leases'] as int? ?? 0,
      activeConnections: json['active_connections'] as int? ?? 0,
      totalConnections: json['total_connections'] as int? ?? 0,
      failedConnections: json['failed_connections'] as int? ?? 0,
      bytesUp: json['bytes_up'] as int? ?? 0,
      bytesDown: json['bytes_down'] as int? ?? 0,
      createdAt: json['created_at'] as int? ?? 0,
      lastError: json['last_error'] as String?,
    );
  }

  String get kindDisplay {
    switch (kind) {
      case TunnelKind.local:
        return 'Local (-L)';
      case TunnelKind.remote:
        return 'Remote (-R)';
      case TunnelKind.dynamic:
        return 'SOCKS5 (-D)';
    }
  }

  String get destinationDisplay {
    if (kind == TunnelKind.dynamic) {
      return 'SOCKS5 dynamic proxy';
    }
    return '$remoteHost:$remotePort';
  }
}

class ShellInfo {
  final int id;
  final String host;
  final String? command;
  final int cols;
  final int rows;
  final int uptimeSecs;
  final bool alive;
  final int attachedClients;

  /// The shell runs a tmux client whose session is also attached from another
  /// terminal (outside Termaxal): that terminal's size. Null otherwise.
  final int? tmuxPeerCols;
  final int? tmuxPeerRows;

  bool get hasTmuxPeer => (tmuxPeerCols ?? 0) > 0 && (tmuxPeerRows ?? 0) > 0;

  ShellInfo({
    required this.id,
    required this.host,
    this.command,
    required this.cols,
    required this.rows,
    required this.uptimeSecs,
    required this.alive,
    required this.attachedClients,
    this.tmuxPeerCols,
    this.tmuxPeerRows,
  });

  factory ShellInfo.fromJson(Map<String, dynamic> json) {
    return ShellInfo(
      id: json['id'] as int? ?? 0,
      host: json['host'] as String? ?? '',
      command: json['command'] as String?,
      cols: json['cols'] as int? ?? 80,
      rows: json['rows'] as int? ?? 24,
      uptimeSecs: json['uptime_secs'] as int? ?? 0,
      alive: json['alive'] as bool? ?? false,
      attachedClients: json['attached_clients'] as int? ?? 0,
      tmuxPeerCols: (json['tmux_peer'] as Map<String, dynamic>?)?['cols'] as int?,
      tmuxPeerRows: (json['tmux_peer'] as Map<String, dynamic>?)?['rows'] as int?,
    );
  }
}

class SftpEntry {
  final String name;

  /// Full path as listed; relative to the walked folder for tree listings.
  final String path;
  final bool isDir;

  /// A symbolic link (shown as a file; removing it never touches its target).
  final bool isSymlink;
  final int size;
  final int modified;
  final int permissions;

  SftpEntry({
    required this.name,
    this.path = '',
    required this.isDir,
    this.isSymlink = false,
    required this.size,
    required this.modified,
    required this.permissions,
  });

  factory SftpEntry.fromJson(Map<String, dynamic> json) {
    return SftpEntry(
      name: json['name'] as String? ?? '',
      path: json['path'] as String? ?? '',
      isDir: json['is_dir'] as bool? ?? false,
      isSymlink: json['is_symlink'] as bool? ?? false,
      size: json['size'] as int? ?? 0,
      modified: json['modified'] as int? ?? 0,
      permissions: json['permissions'] as int? ?? 0,
    );
  }
}

/// A directory listing: the directory as the other side resolved it, and its entries
/// (directories first, then by name).
class DirListing {
  DirListing(this.path, this.entries);
  final String path;
  final List<SftpEntry> entries;
}

class VaultStatus {
  final String path;
  final bool initialized;
  final bool unlocked;
  final int hostCount;
  final int presetCount;
  final int credentialCount;

  VaultStatus({
    required this.path,
    required this.initialized,
    required this.unlocked,
    required this.hostCount,
    required this.presetCount,
    required this.credentialCount,
  });

  factory VaultStatus.fromJson(Map<String, dynamic> json) {
    return VaultStatus(
      path: json['path'] as String? ?? '',
      initialized: json['initialized'] as bool? ?? false,
      unlocked: json['unlocked'] as bool? ?? false,
      hostCount: json['host_count'] as int? ?? 0,
      presetCount: json['preset_count'] as int? ?? 0,
      credentialCount: json['credential_count'] as int? ?? 0,
    );
  }
}

class VaultSyncStatus {
  final bool configured;
  final String? backendType;
  final String? remote;
  final int? lastSyncedAt;
  final String? lastError;

  VaultSyncStatus({
    required this.configured,
    this.backendType,
    this.remote,
    this.lastSyncedAt,
    this.lastError,
  });

  factory VaultSyncStatus.fromJson(Map<String, dynamic> json) {
    String? bType;
    String? rem;
    if (json.containsKey('config') && json['config'] != null) {
      final cfg = json['config'] as Map<String, dynamic>;
      bType = cfg['type'] as String?;
      rem = (cfg['remote_url'] ?? cfg['destination_path']) as String?;
    }
    return VaultSyncStatus(
      configured: json['configured'] as bool? ?? false,
      backendType: bType,
      remote: rem,
      lastSyncedAt: json['last_synced_at'] as int?,
      lastError: json['last_error'] as String?,
    );
  }
}

class VaultHost {
  final String alias;
  final String hostname;
  final int port;
  final String? user;
  final String? identityFile;
  final List<String> tags;

  VaultHost({
    required this.alias,
    required this.hostname,
    this.port = 22,
    this.user,
    this.identityFile,
    this.tags = const [],
  });

  factory VaultHost.fromJson(Map<String, dynamic> json) {
    final t = (json['tags'] as List<dynamic>?) ?? [];
    return VaultHost(
      alias: json['alias'] as String? ?? '',
      hostname: json['hostname'] as String? ?? '',
      port: json['port'] as int? ?? 22,
      user: json['user'] as String?,
      identityFile: json['identity_file'] as String?,
      tags: t.map((e) => e.toString()).toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'alias': alias,
        'hostname': hostname,
        'port': port,
        if (user != null) 'user': user,
        if (identityFile != null) 'identity_file': identityFile,
        'tags': tags,
      };
}

class VaultPresetForward {
  final TunnelKind kind;
  final String bind;
  final int? localPort;
  final String remoteHost;
  final int remotePort;

  VaultPresetForward({
    required this.kind,
    this.bind = '127.0.0.1',
    this.localPort,
    this.remoteHost = 'localhost',
    this.remotePort = 0,
  });

  factory VaultPresetForward.fromJson(Map<String, dynamic> json) {
    return VaultPresetForward(
      kind: parseTunnelKind(json['kind'] as String? ?? 'local'),
      bind: json['bind'] as String? ?? '127.0.0.1',
      localPort: json['local_port'] as int?,
      remoteHost: json['remote_host'] as String? ?? 'localhost',
      remotePort: json['remote_port'] as int? ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'bind': bind,
        if (localPort != null) 'local_port': localPort,
        'remote_host': remoteHost,
        'remote_port': remotePort,
      };

  String get display {
    switch (kind) {
      case TunnelKind.local:
        return '-L $bind:${localPort ?? 0} -> $remoteHost:$remotePort';
      case TunnelKind.remote:
        return '-R $remoteHost:$remotePort <- local:${localPort ?? 0}';
      case TunnelKind.dynamic:
        return '-D $bind:${localPort ?? 0} (SOCKS5)';
    }
  }
}

class VaultPreset {
  final String name;
  final String target;
  final List<VaultPresetForward> forwards;

  VaultPreset({
    required this.name,
    required this.target,
    required this.forwards,
  });

  factory VaultPreset.fromJson(Map<String, dynamic> json) {
    final fwds = (json['forwards'] as List<dynamic>?) ?? [];
    return VaultPreset(
      name: json['name'] as String? ?? '',
      target: json['target'] as String? ?? '',
      forwards: fwds
          .map((e) => VaultPresetForward.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'target': target,
        'forwards': forwards.map((e) => e.toJson()).toList(),
      };
}

class VaultData {
  final List<VaultHost> hosts;
  final List<VaultPreset> presets;
  final Map<String, String> credentials;

  VaultData({
    required this.hosts,
    required this.presets,
    required this.credentials,
  });

  factory VaultData.fromJson(Map<String, dynamic> json) {
    final h = (json['hosts'] as List<dynamic>?) ?? [];
    final p = (json['presets'] as List<dynamic>?) ?? [];
    final c = (json['credentials'] as Map<String, dynamic>?) ?? {};
    return VaultData(
      hosts: h.map((e) => VaultHost.fromJson(e as Map<String, dynamic>)).toList(),
      presets: p.map((e) => VaultPreset.fromJson(e as Map<String, dynamic>)).toList(),
      credentials: c.map((k, v) => MapEntry(k, v.toString())),
    );
  }
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Formats an elapsed duration in whole seconds as a compact human-readable
/// string (e.g. `3661` -> `'1h 1m 1s'`, `90061` -> `'1d 1h 1m 1s'`, `0` -> `'0s'`).
String formatUptime(int seconds) {
  if (seconds <= 0) return '0s';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final secs = seconds % 60;
  final parts = <String>[
    if (days > 0) '${days}d',
    if (hours > 0) '${hours}h',
    if (minutes > 0) '${minutes}m',
    if (secs > 0) '${secs}s',
  ];
  return parts.join(' ');
}

/// Network interface details detected by Termaxal prober.
class NetworkInterfaceInfo {
  final String name;
  final String kind;
  final String label;
  final List<String> ips;
  final bool isUp;

  NetworkInterfaceInfo({
    required this.name,
    required this.kind,
    required this.label,
    required this.ips,
    required this.isUp,
  });

  factory NetworkInterfaceInfo.fromJson(Map<String, dynamic> json) {
    final ipsList = (json['ips'] as List<dynamic>?) ?? [];
    return NetworkInterfaceInfo(
      name: json['name'] as String? ?? '',
      kind: json['kind'] as String? ?? 'unknown',
      label: json['label'] as String? ?? '',
      ips: ipsList.map((e) => e.toString()).toList(),
      isUp: json['is_up'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'kind': kind,
        'label': label,
        'ips': ips,
        'is_up': isUp,
      };
}

/// Target with open SSH service discovered by prober.
class DiscoveredTarget {
  final String host;
  final int port;
  final String networkKind;
  final String? interface;
  final String? banner;
  final int latencyMs;
  final String aliasSuggestion;

  DiscoveredTarget({
    required this.host,
    required this.port,
    required this.networkKind,
    this.interface,
    this.banner,
    required this.latencyMs,
    required this.aliasSuggestion,
  });

  factory DiscoveredTarget.fromJson(Map<String, dynamic> json) {
    return DiscoveredTarget(
      host: json['host'] as String? ?? '',
      port: json['port'] as int? ?? 22,
      networkKind: json['network_kind'] as String? ?? 'lan',
      interface: json['interface'] as String?,
      banner: json['banner'] as String?,
      latencyMs: json['latency_ms'] as int? ?? 0,
      aliasSuggestion: json['alias_suggestion'] as String? ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'network_kind': networkKind,
        if (interface != null) 'interface': interface,
        if (banner != null) 'banner': banner,
        'latency_ms': latencyMs,
        'alias_suggestion': aliasSuggestion,
      };
}

/// Full probe scan results.
class ProbeScanResult {
  final List<NetworkInterfaceInfo> interfaces;
  final List<DiscoveredTarget> discoveredTargets;
  final int tailscalePeersCount;
  final int netbirdPeersCount;
  final int scannedHostsCount;
  final int durationMs;
  final int timestamp;

  ProbeScanResult({
    required this.interfaces,
    required this.discoveredTargets,
    required this.tailscalePeersCount,
    required this.netbirdPeersCount,
    required this.scannedHostsCount,
    required this.durationMs,
    required this.timestamp,
  });

  factory ProbeScanResult.fromJson(Map<String, dynamic> json) {
    final ifaces = (json['interfaces'] as List<dynamic>?) ?? [];
    final targets = (json['discovered_targets'] as List<dynamic>?) ?? [];
    return ProbeScanResult(
      interfaces: ifaces
          .map((e) => NetworkInterfaceInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      discoveredTargets: targets
          .map((e) => DiscoveredTarget.fromJson(e as Map<String, dynamic>))
          .toList(),
      tailscalePeersCount: json['tailscale_peers_count'] as int? ?? 0,
      netbirdPeersCount: json['netbird_peers_count'] as int? ?? 0,
      scannedHostsCount: json['scanned_hosts_count'] as int? ?? 0,
      durationMs: json['duration_ms'] as int? ?? 0,
      timestamp: json['timestamp'] as int? ?? 0,
    );
  }
}

/// SSH key info loaded from ~/.ssh/ or generated by Termaxal.
class SshKeyInfo {
  final String name;
  final String path;
  final String? pubPath;
  final String algorithm;
  final String comment;
  final String publicKey;
  final String fingerprint;
  final bool hasPassphrase;
  final bool isUnencrypted;
  final List<String> warnings;

  SshKeyInfo({
    required this.name,
    required this.path,
    this.pubPath,
    required this.algorithm,
    required this.comment,
    required this.publicKey,
    required this.fingerprint,
    required this.hasPassphrase,
    this.isUnencrypted = false,
    this.warnings = const [],
  });

  factory SshKeyInfo.fromJson(Map<String, dynamic> json) {
    final hasPass = json['has_passphrase'] as bool? ?? false;
    final isUnenc = json['is_unencrypted'] as bool? ?? (!hasPass);
    final rawWarnings = (json['warnings'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [];

    return SshKeyInfo(
      name: json['name'] as String? ?? '',
      path: json['path'] as String? ?? '',
      pubPath: json['pub_path'] as String?,
      algorithm: json['algorithm'] as String? ?? 'ED25519',
      comment: json['comment'] as String? ?? '',
      publicKey: json['public_key'] as String? ?? '',
      fingerprint: json['fingerprint'] as String? ?? '',
      hasPassphrase: hasPass,
      isUnencrypted: isUnenc,
      warnings: rawWarnings,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'path': path,
        if (pubPath != null) 'pub_path': pubPath,
        'algorithm': algorithm,
        'comment': comment,
        'public_key': publicKey,
        'fingerprint': fingerprint,
        'has_passphrase': hasPassphrase,
        'is_unencrypted': isUnencrypted,
        'warnings': warnings,
      };
}

/// Result of generating a new key pair.
class KeyGenResult {
  final SshKeyInfo key;
  final String? privateKeyPem;
  final String authorizedKeysLine;
  final String distributionCmd;

  KeyGenResult({
    required this.key,
    this.privateKeyPem,
    required this.authorizedKeysLine,
    required this.distributionCmd,
  });

  factory KeyGenResult.fromJson(Map<String, dynamic> json) {
    return KeyGenResult(
      key: SshKeyInfo.fromJson(json['key'] as Map<String, dynamic>),
      privateKeyPem: json['private_key_pem'] as String?,
      authorizedKeysLine: json['authorized_keys_line'] as String? ?? '',
      distributionCmd: json['distribution_cmd'] as String? ?? '',
    );
  }
}

/// Result of exporting a public key.
class KeyExportResult {
  final String name;
  final String algorithm;
  final String comment;
  final String fingerprint;
  final String publicKey;
  final String authorizedKeysLine;
  final String installScript;
  final String sshCopyIdCmd;

  KeyExportResult({
    required this.name,
    required this.algorithm,
    required this.comment,
    required this.fingerprint,
    required this.publicKey,
    required this.authorizedKeysLine,
    required this.installScript,
    required this.sshCopyIdCmd,
  });

  factory KeyExportResult.fromJson(Map<String, dynamic> json) {
    return KeyExportResult(
      name: json['name'] as String? ?? '',
      algorithm: json['algorithm'] as String? ?? '',
      comment: json['comment'] as String? ?? '',
      fingerprint: json['fingerprint'] as String? ?? '',
      publicKey: json['public_key'] as String? ?? '',
      authorizedKeysLine: json['authorized_keys_line'] as String? ?? '',
      installScript: json['install_script'] as String? ?? '',
      sshCopyIdCmd: json['ssh_copy_id_cmd'] as String? ?? '',
    );
  }
}

/// Result of installing a local public key onto a remote host via one-time password.
class KeyInstallResult {
  final String host;
  final String user;
  final String keyName;
  final String keyPath;
  final String? pubPath;
  final String fingerprint;
  final bool generatedNewKey;
  final bool alreadyInstalled;
  final bool verified;

  KeyInstallResult({
    required this.host,
    required this.user,
    required this.keyName,
    required this.keyPath,
    this.pubPath,
    required this.fingerprint,
    required this.generatedNewKey,
    required this.alreadyInstalled,
    required this.verified,
  });

  factory KeyInstallResult.fromJson(Map<String, dynamic> json) {
    return KeyInstallResult(
      host: json['host'] as String? ?? '',
      user: json['user'] as String? ?? '',
      keyName: json['key_name'] as String? ?? '',
      keyPath: json['key_path'] as String? ?? '',
      pubPath: json['pub_path'] as String?,
      fingerprint: json['fingerprint'] as String? ?? '',
      generatedNewKey: json['generated_new_key'] as bool? ?? false,
      alreadyInstalled: json['already_installed'] as bool? ?? false,
      verified: json['verified'] as bool? ?? false,
    );
  }
}

class ImportedKeyInfo {
  final String name;
  final String? path;
  final String algorithm;
  final String? publicKey;
  final bool hasPassphrase;

  ImportedKeyInfo({
    required this.name,
    this.path,
    required this.algorithm,
    this.publicKey,
    this.hasPassphrase = false,
  });

  factory ImportedKeyInfo.fromJson(Map<String, dynamic> json) {
    return ImportedKeyInfo(
      name: json['name'] as String? ?? '',
      path: json['path'] as String?,
      algorithm: json['algorithm'] as String? ?? 'ssh-key',
      publicKey: json['public_key'] as String?,
      hasPassphrase: json['has_passphrase'] as bool? ?? false,
    );
  }
}

class ImportResult {
  final String format;
  final String sourceDescription;
  final List<VaultHost> hosts;
  final List<VaultPreset> presets;
  final List<ImportedKeyInfo> keys;
  final List<String> warnings;

  ImportResult({
    required this.format,
    required this.sourceDescription,
    required this.hosts,
    required this.presets,
    required this.keys,
    required this.warnings,
  });

  factory ImportResult.fromJson(Map<String, dynamic> json) {
    return ImportResult(
      format: json['format'] as String? ?? '',
      sourceDescription: json['source_description'] as String? ?? '',
      hosts: (json['hosts'] as List<dynamic>? ?? [])
          .map((e) => VaultHost.fromJson(e as Map<String, dynamic>))
          .toList(),
      presets: (json['presets'] as List<dynamic>? ?? [])
          .map((e) => VaultPreset.fromJson(e as Map<String, dynamic>))
          .toList(),
      keys: (json['keys'] as List<dynamic>? ?? [])
          .map((e) => ImportedKeyInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      warnings: (json['warnings'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

class DesktopScanReport {
  final String? sshConfigPath;
  final List<VaultHost> hosts;
  final List<ImportedKeyInfo> keys;
  final int puttySessionsFound;
  final List<String> notes;

  DesktopScanReport({
    this.sshConfigPath,
    required this.hosts,
    required this.keys,
    required this.puttySessionsFound,
    required this.notes,
  });

  factory DesktopScanReport.fromJson(Map<String, dynamic> json) {
    return DesktopScanReport(
      sshConfigPath: json['ssh_config_path'] as String?,
      hosts: (json['hosts'] as List<dynamic>? ?? [])
          .map((e) => VaultHost.fromJson(e as Map<String, dynamic>))
          .toList(),
      keys: (json['keys'] as List<dynamic>? ?? [])
          .map((e) => ImportedKeyInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      puttySessionsFound: json['putty_sessions_found'] as int? ?? 0,
      notes: (json['notes'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

class ImportCommitResult {
  final int hostsImported;
  final int presetsImported;
  final bool savedToVault;
  final bool savedToSshConfig;
  final List<String> notes;

  ImportCommitResult({
    required this.hostsImported,
    required this.presetsImported,
    required this.savedToVault,
    required this.savedToSshConfig,
    required this.notes,
  });

  factory ImportCommitResult.fromJson(Map<String, dynamic> json) {
    return ImportCommitResult(
      hostsImported: json['hosts_imported'] as int? ?? 0,
      presetsImported: json['presets_imported'] as int? ?? 0,
      savedToVault: json['saved_to_vault'] as bool? ?? false,
      savedToSshConfig: json['saved_to_ssh_config'] as bool? ?? false,
      notes: (json['notes'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

/// Editable tab configuration definition.
class ViewTabDef {
  final String id;
  final String defaultTitle;
  String customTitle;
  final int iconCodePoint;
  bool isVisible;

  ViewTabDef({
    required this.id,
    required this.defaultTitle,
    String? customTitle,
    required this.iconCodePoint,
    this.isVisible = true,
  }) : customTitle = customTitle ?? defaultTitle;

  String get displayTitle => customTitle.trim().isEmpty ? defaultTitle : customTitle;

  factory ViewTabDef.fromJson(Map<String, dynamic> json) {
    return ViewTabDef(
      id: json['id'] as String,
      defaultTitle: json['default_title'] as String? ?? '',
      customTitle: json['custom_title'] as String?,
      iconCodePoint: json['icon_code_point'] as int? ?? 0xe62a,
      isVisible: json['is_visible'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'default_title': defaultTitle,
        'custom_title': customTitle,
        'icon_code_point': iconCodePoint,
        'is_visible': isVisible,
      };

  ViewTabDef copyWith({
    String? customTitle,
    bool? isVisible,
  }) {
    return ViewTabDef(
      id: id,
      defaultTitle: defaultTitle,
      customTitle: customTitle ?? this.customTitle,
      iconCodePoint: iconCodePoint,
      isVisible: isVisible ?? this.isVisible,
    );
  }
}

