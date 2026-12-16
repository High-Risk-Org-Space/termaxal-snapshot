//! Wire protocol: JSON-RPC 2.0, one JSON object per line (NDJSON), UTF-8.
//!
//! Chosen over Protobuf for Phase 1 because any language (bash + `socat`,
//! Python, Node, Dart) can speak it with zero codegen.
//!
//! Method name constants are in [`method`]. Groups:
//!
//! * Daemon / tunnels: `daemon.status`, `daemon.shutdown`, `tunnel.up`,
//!   `tunnel.release`, `tunnel.down`, `tunnel.list`.
//! * SFTP: `sftp.list`, `sftp.read`, `sftp.write`, `sftp.remove`, `sftp.mkdir`,
//!   `sftp.stat`, `sftp.walk`, `sftp.rename`, `sftp.setstat`, `sftp.copy`.
//! * Shells / diagnostics: `shell.open`, `shell.stream`, `shell.resize`,
//!   `shell.kill`, `shell.list`, `diagnose.connect`.
//! * Vault: `vault.status`, `vault.init`, `vault.unlock`, `vault.lock`,
//!   `vault.list`, `vault.add_host`, `vault.remove_host`, `vault.add_preset`,
//!   `vault.remove_preset`, `vault.set_credential`, `vault.get_credential`,
//!   `vault.remove_credential`, `vault.change_passphrase`, `vault.apply_preset`,
//!   `vault.sync_status`, `vault.sync_config`, `vault.sync_push`,
//!   `vault.sync_pull`.
//! * Other: `handoff.create`, `handoff.resolve`, `probe.interfaces`,
//!   `probe.scan`, `key.list`, `key.generate`, `key.export`, `key.install`,
//!   `import.detect`, `import.parse`, `import.commit`, `import.scan_desktop`,
//!   `import.key`.
//!
//! Leases: every `tunnel.up` returns a lease. Identical requests (same host,
//! remote and bind address) share one listener and bump its refcount. A lease
//! is *connection-scoped* by default and is dropped automatically when the IPC
//! connection that created it closes, so a crashed client never leaks a
//! tunnel. Pass `persist: true` to keep it until an explicit
//! `tunnel.release` / `tunnel.down`.

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const JSONRPC: &str = "2.0";

/// JSON-RPC method name constants (see the crate-level / module docs).
pub mod method {
    pub const DAEMON_STATUS: &str = "daemon.status";
    pub const DAEMON_SHUTDOWN: &str = "daemon.shutdown";
    pub const TUNNEL_UP: &str = "tunnel.up";
    pub const TUNNEL_RELEASE: &str = "tunnel.release";
    pub const TUNNEL_DOWN: &str = "tunnel.down";
    pub const TUNNEL_LIST: &str = "tunnel.list";
    pub const SFTP_LIST: &str = "sftp.list";
    pub const SFTP_READ: &str = "sftp.read";
    pub const SFTP_WRITE: &str = "sftp.write";
    pub const SFTP_REMOVE: &str = "sftp.remove";
    pub const SFTP_MKDIR: &str = "sftp.mkdir";
    pub const SFTP_STAT: &str = "sftp.stat";
    pub const SFTP_WALK: &str = "sftp.walk";
    pub const SFTP_RENAME: &str = "sftp.rename";
    pub const SFTP_SETSTAT: &str = "sftp.setstat";
    pub const SFTP_COPY: &str = "sftp.copy";
    pub const SHELL_OPEN: &str = "shell.open";
    pub const DIAGNOSE_CONNECT: &str = "diagnose.connect";
    pub const SHELL_STREAM: &str = "shell.stream";
    pub const SHELL_RESIZE: &str = "shell.resize";
    pub const SHELL_KILL: &str = "shell.kill";
    pub const SHELL_LIST: &str = "shell.list";
    pub const VAULT_STATUS: &str = "vault.status";
    pub const VAULT_INIT: &str = "vault.init";
    pub const VAULT_UNLOCK: &str = "vault.unlock";
    pub const VAULT_LOCK: &str = "vault.lock";
    pub const VAULT_LIST: &str = "vault.list";
    pub const VAULT_ADD_HOST: &str = "vault.add_host";
    pub const VAULT_REMOVE_HOST: &str = "vault.remove_host";
    pub const VAULT_ADD_PRESET: &str = "vault.add_preset";
    pub const VAULT_REMOVE_PRESET: &str = "vault.remove_preset";
    pub const VAULT_SET_CREDENTIAL: &str = "vault.set_credential";
    pub const VAULT_GET_CREDENTIAL: &str = "vault.get_credential";
    pub const VAULT_REMOVE_CREDENTIAL: &str = "vault.remove_credential";
    pub const VAULT_CHANGE_PASSPHRASE: &str = "vault.change_passphrase";
    pub const VAULT_APPLY_PRESET: &str = "vault.apply_preset";
    pub const VAULT_SYNC_STATUS: &str = "vault.sync_status";
    pub const VAULT_SYNC_CONFIG: &str = "vault.sync_config";
    pub const VAULT_SYNC_PUSH: &str = "vault.sync_push";
    pub const VAULT_SYNC_PULL: &str = "vault.sync_pull";
    pub const HANDOFF_CREATE: &str = "handoff.create";
    pub const HANDOFF_RESOLVE: &str = "handoff.resolve";
    pub const PROBE_INTERFACES: &str = "probe.interfaces";
    pub const PROBE_SCAN: &str = "probe.scan";
    pub const KEY_LIST: &str = "key.list";
    pub const KEY_GENERATE: &str = "key.generate";
    pub const KEY_EXPORT: &str = "key.export";
    pub const KEY_INSTALL: &str = "key.install";
    pub const IMPORT_DETECT: &str = "import.detect";
    pub const IMPORT_PARSE: &str = "import.parse";
    pub const IMPORT_COMMIT: &str = "import.commit";
    pub const IMPORT_SCAN_DESKTOP: &str = "import.scan_desktop";
    pub const IMPORT_KEY: &str = "import.key";
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Request {
    pub jsonrpc: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<Value>,
    pub method: String,
    #[serde(default, skip_serializing_if = "Value::is_null")]
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Response {
    pub jsonrpc: String,
    pub id: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

impl Response {
    pub fn ok(id: Value, result: Value) -> Self {
        Self {
            jsonrpc: JSONRPC.into(),
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: Value, error: RpcError) -> Self {
        Self {
            jsonrpc: JSONRPC.into(),
            id,
            result: None,
            error: Some(error),
        }
    }
}

impl From<&crate::Error> for RpcError {
    fn from(e: &crate::Error) -> Self {
        RpcError {
            code: e.code(),
            message: e.to_string(),
            data: e.data(),
        }
    }
}

impl From<crate::Error> for RpcError {
    fn from(e: crate::Error) -> Self {
        RpcError::from(&e)
    }
}

fn default_remote_host() -> String {
    "localhost".into()
}

fn default_bind() -> String {
    "127.0.0.1".into()
}

/// Port forward / proxy request (`-L` Local, `-R` Remote, `-D` Dynamic SOCKS5).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelUpParams {
    #[serde(default)]
    pub kind: TunnelKind,
    /// `alias` from ~/.ssh/config, or `[user@]host[:port]`.
    pub host: String,
    /// For `Local`: destination as seen from the SSH server.
    /// For `Remote`: bind address on the SSH server (default `localhost`).
    /// Ignored for `Dynamic` (SOCKS5).
    #[serde(default = "default_remote_host")]
    pub remote_host: String,
    #[serde(default)]
    pub remote_port: u16,
    /// For `Local`/`Dynamic`: preferred local listener port (`None`/0 = free port).
    /// For `Remote`: local target port to connect to when a remote client arrives.
    #[serde(default)]
    pub local_port: Option<u16>,
    #[serde(default = "default_bind")]
    pub bind: String,
    /// Fail with `PORT_IN_USE` instead of falling back to an ephemeral port
    /// when `local_port` is taken.
    #[serde(default)]
    pub strict_port: bool,
    /// Keep the lease after this IPC connection closes.
    #[serde(default)]
    pub persist: bool,
    /// Extra private key to try first (path on the daemon's machine).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    /// SHA256 fingerprint the user has confirmed for an unknown host; it is
    /// appended to known_hosts on success. Never overrides a *changed* key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TunnelKind {
    #[default]
    Local,
    Remote,
    Dynamic,
}

impl TunnelKind {
    pub fn flag(self) -> &'static str {
        match self {
            TunnelKind::Local => "-L",
            TunnelKind::Remote => "-R",
            TunnelKind::Dynamic => "-D",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelInfo {
    pub id: u64,
    pub kind: TunnelKind,
    /// Canonical `user@host:port` of the SSH server.
    pub host: String,
    /// What the user typed (alias), for display.
    pub alias: String,
    pub remote_host: String,
    pub remote_port: u16,
    pub bind: String,
    pub local_port: u16,
    /// True when `local_port` differs from the requested port.
    pub port_reassigned: bool,
    pub leases: usize,
    pub persistent_leases: usize,
    pub active_connections: u64,
    pub total_connections: u64,
    pub failed_connections: u64,
    pub bytes_up: u64,
    pub bytes_down: u64,
    pub created_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelUpResult {
    pub lease_id: u64,
    /// False when an existing tunnel was reused.
    pub created: bool,
    pub tunnel: TunnelInfo,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LeaseParams {
    pub lease_id: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReleaseResult {
    pub tunnel_id: u64,
    pub tunnel_closed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelIdParams {
    pub id: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelList {
    pub tunnels: Vec<TunnelInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionInfo {
    pub host: String,
    pub connected: bool,
    pub channels_opened: u64,
    pub connected_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonStatus {
    pub version: String,
    /// Exact build of the running daemon, e.g. `0.1.11+85.ed30c60`. A daemon keeps
    /// running across app updates, so clients compare this with their own build.
    #[serde(default)]
    pub build: String,
    pub pid: u32,
    pub uptime_secs: u64,
    pub socket: String,
    pub sessions: Vec<SessionInfo>,
    pub tunnels: usize,
}

fn default_cwd() -> String {
    ".".into()
}

fn default_sftp_read_len() -> u32 {
    64 * 1024
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub is_symlink: bool,
    pub size: u64,
    pub modified: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permissions: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpListParams {
    pub host: String,
    #[serde(default = "default_cwd")]
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpListResult {
    pub host: String,
    pub path: String,
    pub canonical_path: String,
    pub entries: Vec<SftpEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpReadParams {
    pub host: String,
    pub path: String,
    #[serde(default)]
    pub offset: u64,
    #[serde(default = "default_sftp_read_len")]
    pub length: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpReadResult {
    pub path: String,
    pub data_base64: String,
    pub bytes_read: usize,
    pub eof: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWriteParams {
    pub host: String,
    pub path: String,
    pub data_base64: String,
    #[serde(default)]
    pub offset: u64,
    #[serde(default)]
    pub truncate: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWriteResult {
    pub path: String,
    pub bytes_written: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpRemoveParams {
    pub host: String,
    pub path: String,
    #[serde(default)]
    pub is_dir: bool,
    /// Remove a directory with everything in it (symlinks inside are removed,
    /// never followed).
    #[serde(default)]
    pub recursive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpMkdirParams {
    pub host: String,
    pub path: String,
    /// Also create missing parents, and succeed if the directory exists (`mkdir -p`).
    #[serde(default)]
    pub parents: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

/// Which host an SFTP request goes to, and how to log in.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SftpTarget {
    pub host: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpStatParams {
    #[serde(flatten)]
    pub target: SftpTarget,
    pub path: String,
    /// Describe what a symlink points to instead of the link itself.
    #[serde(default)]
    pub follow: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpStatResult {
    pub path: String,
    /// False when nothing exists at `path` (not an error).
    pub exists: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entry: Option<SftpEntry>,
    /// Where a symlink points.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_target: Option<String>,
}

fn default_walk_limit() -> usize {
    200_000
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWalkParams {
    #[serde(flatten)]
    pub target: SftpTarget,
    pub path: String,
    /// Stop after this many entries (`truncated` is then set).
    #[serde(default = "default_walk_limit")]
    pub max_entries: usize,
}

/// Everything below a directory. Each entry's `path` is relative to `root`
/// ("a/b.txt"); symlinked directories are listed but not entered.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWalkResult {
    pub root: String,
    pub entries: Vec<SftpEntry>,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpRenameParams {
    #[serde(flatten)]
    pub target: SftpTarget,
    pub from: String,
    pub to: String,
    /// Replace an existing file at `to` (never a directory). SFTP v3 rename
    /// refuses existing targets, so the old file is moved aside first and only
    /// deleted once the rename succeeded.
    #[serde(default)]
    pub overwrite: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpSetstatParams {
    #[serde(flatten)]
    pub target: SftpTarget,
    pub path: String,
    /// Permission bits (e.g. 0o644); file type bits are ignored.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permissions: Option<u32>,
    /// Modification time, Unix seconds (access time is set to the same).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mtime: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpCopyParams {
    #[serde(flatten)]
    pub target: SftpTarget,
    pub from: String,
    pub to: String,
    /// Replace existing files at the destination.
    #[serde(default)]
    pub overwrite: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpCopyResult {
    pub files: u64,
    pub bytes: u64,
    /// Symlinks found and not copied.
    #[serde(default)]
    pub links_skipped: u64,
}

fn default_term() -> String {
    "xterm-256color".into()
}

fn default_cols() -> u32 {
    80
}

fn default_rows() -> u32 {
    24
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellOpenParams {
    pub host: String,
    #[serde(default = "default_term")]
    pub term: String,
    #[serde(default = "default_cols")]
    pub cols: u32,
    #[serde(default = "default_rows")]
    pub rows: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for an encrypted SSH private key (one-shot, never stored).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellOpenResult {
    pub shell_id: u64,
    pub host: String,
    pub cols: u32,
    pub rows: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellStreamParams {
    pub shell_id: u64,
    #[serde(default = "default_true")]
    pub replay: bool,
    /// Receive in-band PTY size notices (see `shell::SIZE_NOTICE_PREFIX`).
    #[serde(default)]
    pub size_events: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellStreamResult {
    pub connected: bool,
    pub shell_id: u64,
    pub cols: u32,
    pub rows: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellResizeParams {
    pub shell_id: u64,
    pub cols: u32,
    pub rows: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellKillParams {
    pub shell_id: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellInfo {
    pub id: u64,
    pub host: String,
    pub command: Option<String>,
    pub cols: u32,
    pub rows: u32,
    pub uptime_secs: u64,
    pub alive: bool,
    pub attached_clients: usize,
    /// The shell's foreground process is a tmux client whose session is also
    /// attached from another terminal: that terminal's size (local Unix shells only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tmux_peer: Option<TmuxPeer>,
}

/// Size of another tmux client attached to the same session as a shell's tmux
/// client (the most recently active one if there are several).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TmuxPeer {
    pub cols: u32,
    pub rows: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShellList {
    pub shells: Vec<ShellInfo>,
}

pub use crate::vault::{
    VaultData, VaultHost, VaultPreset, VaultPresetForward, VaultStatus, VaultSyncConfig,
    VaultSyncStatus,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultPassphraseParams {
    pub passphrase: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultRemoveHostParams {
    pub alias: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultRemovePresetParams {
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultSetCredentialParams {
    pub key: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultGetCredentialParams {
    pub key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultRemoveCredentialParams {
    pub key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultChangePassphraseParams {
    pub old_passphrase: String,
    pub new_passphrase: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultApplyPresetParams {
    pub name: String,
    #[serde(default)]
    pub persist: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoffCreateParams {
    pub host: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shell_id: Option<u64>,
    #[serde(default)]
    pub active_tunnels: Vec<crate::handoff::HandoffTunnel>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoffCreateResult {
    pub token: String,
    pub uri: String,
    pub expires_in_secs: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoffResolveParams {
    pub token: String,
}

pub use crate::importer::{
    DesktopScanReport, ImportFormat, ImportResult, ImportedKeyInfo, detect_format, parse_import,
    scan_desktop,
};
pub use crate::keymgr::{
    KeyExportParams, KeyExportResult, KeyGenParams, KeyGenResult, KeyInstallParams,
    KeyInstallResult, SshKeyInfo,
};
pub use crate::probe::{DiscoveredTarget, NetworkInterfaceInfo, ProbeScanParams, ProbeScanResult};

fn default_auto_format() -> String {
    "auto".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportDetectParams {
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_hint: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportParseParams {
    pub content: String,
    #[serde(default = "default_auto_format")]
    pub format: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportCommitParams {
    #[serde(default)]
    pub hosts: Vec<VaultHost>,
    #[serde(default)]
    pub presets: Vec<VaultPreset>,
    /// Whether to commit into vault (requires vault unlocked if true)
    #[serde(default = "default_true")]
    pub to_vault: bool,
    /// Whether to append hosts to ~/.ssh/config
    #[serde(default)]
    pub to_ssh_config: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportCommitResult {
    pub hosts_imported: usize,
    pub presets_imported: usize,
    pub saved_to_vault: bool,
    pub saved_to_ssh_config: bool,
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportKeyParams {
    pub name: String,
    pub private_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub public_key: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn method_names_are_unique_and_dotted() {
        let names = [
            method::DAEMON_STATUS,
            method::DAEMON_SHUTDOWN,
            method::TUNNEL_UP,
            method::TUNNEL_RELEASE,
            method::TUNNEL_DOWN,
            method::TUNNEL_LIST,
            method::SFTP_LIST,
            method::SFTP_READ,
            method::SFTP_WRITE,
            method::SFTP_REMOVE,
            method::SFTP_MKDIR,
            method::SFTP_STAT,
            method::SFTP_WALK,
            method::SFTP_RENAME,
            method::SFTP_SETSTAT,
            method::SFTP_COPY,
            method::SHELL_OPEN,
            method::DIAGNOSE_CONNECT,
            method::SHELL_STREAM,
            method::SHELL_RESIZE,
            method::SHELL_KILL,
            method::SHELL_LIST,
            method::VAULT_STATUS,
            method::VAULT_INIT,
            method::VAULT_UNLOCK,
            method::VAULT_LOCK,
            method::VAULT_LIST,
            method::VAULT_ADD_HOST,
            method::VAULT_REMOVE_HOST,
            method::VAULT_ADD_PRESET,
            method::VAULT_REMOVE_PRESET,
            method::VAULT_SET_CREDENTIAL,
            method::VAULT_GET_CREDENTIAL,
            method::VAULT_REMOVE_CREDENTIAL,
            method::VAULT_CHANGE_PASSPHRASE,
            method::VAULT_APPLY_PRESET,
            method::VAULT_SYNC_STATUS,
            method::VAULT_SYNC_CONFIG,
            method::VAULT_SYNC_PUSH,
            method::VAULT_SYNC_PULL,
            method::HANDOFF_CREATE,
            method::HANDOFF_RESOLVE,
            method::PROBE_INTERFACES,
            method::PROBE_SCAN,
            method::KEY_LIST,
            method::KEY_GENERATE,
            method::KEY_EXPORT,
            method::KEY_INSTALL,
            method::IMPORT_DETECT,
            method::IMPORT_PARSE,
            method::IMPORT_COMMIT,
            method::IMPORT_SCAN_DESKTOP,
            method::IMPORT_KEY,
        ];
        let mut seen = std::collections::HashSet::new();
        for n in names {
            assert!(seen.insert(n), "duplicate method name {n}");
            let (ns, verb) = n.split_once('.').expect("namespace.verb");
            assert!(!ns.is_empty() && !verb.is_empty(), "{n}");
            assert!(
                n.chars()
                    .all(|c| c.is_ascii_lowercase() || c == '.' || c == '_'),
                "{n}"
            );
        }
    }

    #[test]
    fn request_omits_absent_id_and_null_params() {
        let req = Request {
            jsonrpc: JSONRPC.into(),
            id: None,
            method: method::DAEMON_STATUS.into(),
            params: Value::Null,
        };
        let v = serde_json::to_value(&req).unwrap();
        assert_eq!(v, json!({"jsonrpc": "2.0", "method": "daemon.status"}));

        // And a bare notification parses back with defaults.
        let back: Request = serde_json::from_value(v).unwrap();
        assert!(back.id.is_none());
        assert!(back.params.is_null());
    }

    #[test]
    fn request_roundtrips_id_and_params() {
        let raw = json!({"jsonrpc": "2.0", "id": 7, "method": "tunnel.list", "params": {"x": 1}});
        let req: Request = serde_json::from_value(raw.clone()).unwrap();
        assert_eq!(req.id, Some(json!(7)));
        assert_eq!(req.method, method::TUNNEL_LIST);
        assert_eq!(serde_json::to_value(&req).unwrap(), raw);
    }

    #[test]
    fn response_ok_and_err_serialize_exclusive_fields() {
        let ok = serde_json::to_value(Response::ok(json!(1), json!({"a": true}))).unwrap();
        assert_eq!(
            ok,
            json!({"jsonrpc": "2.0", "id": 1, "result": {"a": true}})
        );

        let err = Response::err(
            json!("abc"),
            RpcError {
                code: crate::error::code::NOT_FOUND,
                message: "x not found".into(),
                data: None,
            },
        );
        let v = serde_json::to_value(err).unwrap();
        assert_eq!(
            v,
            json!({"jsonrpc": "2.0", "id": "abc", "error": {"code": -32015, "message": "x not found"}})
        );
    }

    #[test]
    fn rpc_error_from_engine_error_carries_code_message_and_data() {
        let e = crate::Error::PortInUse {
            addr: "127.0.0.1:8080".into(),
        };
        let r = RpcError::from(&e);
        assert_eq!(r.code, crate::error::code::PORT_IN_USE);
        assert_eq!(r.message, "local address 127.0.0.1:8080 is already in use");
        assert_eq!(r.data, Some(json!({"addr": "127.0.0.1:8080"})));

        let r = RpcError::from(crate::Error::Other("boom".into()));
        assert_eq!(r.code, crate::error::code::INTERNAL);
        assert_eq!(r.message, "boom");
        assert!(r.data.is_none());
    }

    #[test]
    fn tunnel_up_params_defaults() {
        let p: TunnelUpParams = serde_json::from_value(json!({"host": "web"})).unwrap();
        assert_eq!(p.kind, TunnelKind::Local);
        assert_eq!(p.host, "web");
        assert_eq!(p.remote_host, "localhost");
        assert_eq!(p.remote_port, 0);
        assert_eq!(p.local_port, None);
        assert_eq!(p.bind, "127.0.0.1");
        assert!(!p.strict_port);
        assert!(!p.persist);
        assert!(p.identity.is_none());
        assert!(p.trust_host_key.is_none());
        assert!(p.key_passphrase.is_none());

        // Optional secrets/identities are not emitted when absent.
        let v = serde_json::to_value(&p).unwrap();
        let obj = v.as_object().unwrap();
        for k in ["identity", "trust_host_key", "key_passphrase"] {
            assert!(!obj.contains_key(k), "{k} should be skipped");
        }
    }

    #[test]
    fn tunnel_kind_wire_names_and_flags() {
        for (kind, wire, flag) in [
            (TunnelKind::Local, "local", "-L"),
            (TunnelKind::Remote, "remote", "-R"),
            (TunnelKind::Dynamic, "dynamic", "-D"),
        ] {
            assert_eq!(serde_json::to_value(kind).unwrap(), json!(wire));
            assert_eq!(
                serde_json::from_value::<TunnelKind>(json!(wire)).unwrap(),
                kind
            );
            assert_eq!(kind.flag(), flag);
        }
        assert!(serde_json::from_value::<TunnelKind>(json!("Local")).is_err());
    }

    #[test]
    fn sftp_param_defaults() {
        let l: SftpListParams = serde_json::from_value(json!({"host": "h"})).unwrap();
        assert_eq!(l.path, ".");

        let r: SftpReadParams = serde_json::from_value(json!({"host": "h", "path": "/f"})).unwrap();
        assert_eq!(r.offset, 0);
        assert_eq!(r.length, 64 * 1024);

        let w: SftpWriteParams =
            serde_json::from_value(json!({"host": "h", "path": "/f", "data_base64": ""})).unwrap();
        assert_eq!(w.offset, 0);
        assert!(!w.truncate);

        let walk: SftpWalkParams =
            serde_json::from_value(json!({"host": "h", "path": "/"})).unwrap();
        assert_eq!(walk.max_entries, 200_000);
        assert_eq!(walk.target.host, "h");
    }

    #[test]
    fn sftp_target_is_flattened_on_the_wire() {
        let p = SftpStatParams {
            target: SftpTarget {
                host: "h".into(),
                identity: Some("~/.ssh/id".into()),
                ..SftpTarget::default()
            },
            path: "/etc".into(),
            follow: true,
        };
        let v = serde_json::to_value(&p).unwrap();
        assert_eq!(
            v,
            json!({"host": "h", "identity": "~/.ssh/id", "path": "/etc", "follow": true})
        );
        let back: SftpStatParams = serde_json::from_value(v).unwrap();
        assert_eq!(back.target.host, "h");
        assert_eq!(back.target.identity.as_deref(), Some("~/.ssh/id"));
        assert!(back.follow);
    }

    #[test]
    fn shell_param_defaults() {
        let o: ShellOpenParams = serde_json::from_value(json!({"host": "h"})).unwrap();
        assert_eq!(o.term, "xterm-256color");
        assert_eq!((o.cols, o.rows), (80, 24));
        assert!(o.command.is_none());

        let s: ShellStreamParams = serde_json::from_value(json!({"shell_id": 3})).unwrap();
        assert!(s.replay, "replay defaults to true");
        assert!(!s.size_events);
    }

    #[test]
    fn import_param_defaults() {
        let p: ImportParseParams = serde_json::from_value(json!({"content": ""})).unwrap();
        assert_eq!(p.format, "auto");

        let c: ImportCommitParams = serde_json::from_value(json!({})).unwrap();
        assert!(c.hosts.is_empty() && c.presets.is_empty());
        assert!(c.to_vault, "to_vault defaults to true");
        assert!(!c.to_ssh_config);
    }

    #[test]
    fn daemon_status_tolerates_missing_build() {
        // Older daemons did not report `build`.
        let s: DaemonStatus = serde_json::from_value(json!({
            "version": "0.1.0", "pid": 1, "uptime_secs": 2, "socket": "/s",
            "sessions": [], "tunnels": 0
        }))
        .unwrap();
        assert_eq!(s.build, "");
    }

    #[test]
    fn sftp_rename_copy_setstat_defaults_and_skips() {
        let r: SftpRenameParams =
            serde_json::from_value(json!({"host": "h", "from": "a", "to": "b"})).unwrap();
        assert!(!r.overwrite, "rename never overwrites unless asked");

        let c: SftpCopyParams =
            serde_json::from_value(json!({"host": "h", "from": "a", "to": "b"})).unwrap();
        assert!(!c.overwrite);

        let res: SftpCopyResult = serde_json::from_value(json!({"files": 2, "bytes": 9})).unwrap();
        assert_eq!(res.links_skipped, 0);

        let s: SftpSetstatParams =
            serde_json::from_value(json!({"host": "h", "path": "/f"})).unwrap();
        assert!(s.permissions.is_none() && s.mtime.is_none());
        // Absent options are omitted, not serialized as null.
        let v = serde_json::to_value(&s).unwrap();
        assert!(v.get("permissions").is_none() && v.get("mtime").is_none());
    }

    #[test]
    fn handoff_create_params_optional_fields_omitted() {
        let p: HandoffCreateParams = serde_json::from_value(json!({"host": "h"})).unwrap();
        assert!(p.command.is_none() && p.cwd.is_none() && p.shell_id.is_none());
        assert!(p.active_tunnels.is_empty());
        assert_eq!(
            serde_json::to_value(&p).unwrap(),
            json!({"host": "h", "active_tunnels": []})
        );
    }

    #[test]
    fn vault_apply_preset_persist_defaults_false() {
        let p: VaultApplyPresetParams = serde_json::from_value(json!({"name": "n"})).unwrap();
        assert!(!p.persist);
        // Required fields stay required.
        assert!(serde_json::from_value::<VaultApplyPresetParams>(json!({})).is_err());
        assert!(
            serde_json::from_value::<VaultChangePassphraseParams>(json!({"old_passphrase": "a"}))
                .is_err()
        );
    }

    #[test]
    fn import_detect_and_key_params_omit_absent_options() {
        let d: ImportDetectParams = serde_json::from_value(json!({"content": "x"})).unwrap();
        assert!(d.file_hint.is_none());
        assert_eq!(serde_json::to_value(&d).unwrap(), json!({"content": "x"}));

        let k: ImportKeyParams =
            serde_json::from_value(json!({"name": "n", "private_key": "k"})).unwrap();
        assert!(k.public_key.is_none());
        assert_eq!(
            serde_json::to_value(&k).unwrap(),
            json!({"name": "n", "private_key": "k"})
        );
    }

    #[test]
    fn shell_info_omits_absent_tmux_peer_and_roundtrips_it() {
        let mut info: ShellInfo = serde_json::from_value(json!({
            "id": 1, "host": "h", "command": null, "cols": 80, "rows": 24,
            "uptime_secs": 5, "alive": true, "attached_clients": 0
        }))
        .unwrap();
        assert!(info.tmux_peer.is_none());
        assert!(
            serde_json::to_value(&info)
                .unwrap()
                .get("tmux_peer")
                .is_none()
        );

        info.tmux_peer = Some(TmuxPeer {
            cols: 100,
            rows: 30,
        });
        let back: ShellInfo = serde_json::from_value(serde_json::to_value(&info).unwrap()).unwrap();
        assert_eq!(
            back.tmux_peer,
            Some(TmuxPeer {
                cols: 100,
                rows: 30
            })
        );
    }
}
