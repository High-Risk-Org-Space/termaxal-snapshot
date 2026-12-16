//! Decentralized End-to-End Encrypted (E2EE) Configuration Vault.
//!
//! Stores SSH host aliases, connection presets, and sensitive credentials
//! in an encrypted envelope protected by Argon2id (key derivation) and
//! ChaCha20-Poly1305 (authenticated symmetric encryption).
//!
//! File persistence: `~/.config/termaxal/vault.enc` or `$TERMAXAL_VAULT` (mode 0600).

use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use argon2::Argon2;
use base64ct::{Base64, Encoding};
use chacha20poly1305::{
    ChaCha20Poly1305, Key, Nonce,
    aead::{Aead, KeyInit},
};
use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};
use crate::paths::{ensure_private_dir, vault_path};
use crate::protocol::TunnelKind;

pub const VAULT_VERSION: u32 = 1;

/// Configuration for decentralized remote vault synchronization.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum VaultSyncConfig {
    Git {
        remote_url: String,
        #[serde(default = "default_git_branch")]
        branch: String,
    },
    File {
        destination_path: String,
    },
}

fn default_git_branch() -> String {
    "main".into()
}

/// Status of decentralized synchronization.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct VaultSyncStatus {
    pub configured: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<VaultSyncConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_synced_at: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
}

/// A host entry stored in the encrypted vault.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VaultHost {
    pub alias: String,
    pub hostname: String,
    #[serde(default = "default_ssh_port")]
    pub port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity_file: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

fn default_ssh_port() -> u16 {
    22
}

fn default_bind() -> String {
    "127.0.0.1".into()
}

fn default_remote_host() -> String {
    "localhost".into()
}

/// A port-forward definition inside a saved preset.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VaultPresetForward {
    #[serde(default)]
    pub kind: TunnelKind,
    #[serde(default = "default_bind")]
    pub bind: String,
    #[serde(default)]
    pub local_port: Option<u16>,
    #[serde(default = "default_remote_host")]
    pub remote_host: String,
    #[serde(default)]
    pub remote_port: u16,
}

impl VaultPresetForward {
    pub fn local(local_port: Option<u16>, remote_host: String, remote_port: u16) -> Self {
        Self {
            kind: TunnelKind::Local,
            bind: default_bind(),
            local_port,
            remote_host,
            remote_port,
        }
    }

    pub fn dynamic(local_port: u16) -> Self {
        Self {
            kind: TunnelKind::Dynamic,
            bind: default_bind(),
            local_port: Some(local_port),
            remote_host: "socks5".into(),
            remote_port: 0,
        }
    }

    pub fn remote(remote_host: String, remote_port: u16, local_port: u16) -> Self {
        Self {
            kind: TunnelKind::Remote,
            bind: default_bind(),
            local_port: Some(local_port),
            remote_host,
            remote_port,
        }
    }

    /// Parse an ssh-like forward spec:
    /// - Local: `[bind:]local:remote_host:remote_port` or `local:remote_port` or `port`
    /// - Dynamic: `local_port`
    /// - Remote: `[remote_bind:]remote_port:local_port`
    pub fn parse_spec(kind: TunnelKind, spec: &str) -> Result<Self> {
        match kind {
            TunnelKind::Local => {
                let parts: Vec<&str> = spec.split(':').collect();
                match parts.len() {
                    1 => {
                        let port: u16 = parts[0].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid port: {}", parts[0]))
                        })?;
                        Ok(Self::local(Some(port), default_remote_host(), port))
                    }
                    2 => {
                        let lport: u16 = parts[0].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid local port: {}", parts[0]))
                        })?;
                        let rport: u16 = parts[1].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid remote port: {}", parts[1]))
                        })?;
                        Ok(Self::local(Some(lport), default_remote_host(), rport))
                    }
                    3 => {
                        let lport: u16 = parts[0].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid local port: {}", parts[0]))
                        })?;
                        let rhost = parts[1].to_string();
                        let rport: u16 = parts[2].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid remote port: {}", parts[2]))
                        })?;
                        Ok(Self::local(Some(lport), rhost, rport))
                    }
                    4 => {
                        let bind = parts[0].to_string();
                        let lport: u16 = parts[1].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid local port: {}", parts[1]))
                        })?;
                        let rhost = parts[2].to_string();
                        let rport: u16 = parts[3].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid remote port: {}", parts[3]))
                        })?;
                        Ok(Self {
                            kind: TunnelKind::Local,
                            bind,
                            local_port: Some(lport),
                            remote_host: rhost,
                            remote_port: rport,
                        })
                    }
                    _ => Err(Error::InvalidParams(format!(
                        "invalid local forward spec: {spec}"
                    ))),
                }
            }
            TunnelKind::Dynamic => {
                let port: u16 = spec.parse().map_err(|_| {
                    Error::InvalidParams(format!("invalid dynamic socks port: {spec}"))
                })?;
                Ok(Self::dynamic(port))
            }
            TunnelKind::Remote => {
                let parts: Vec<&str> = spec.split(':').collect();
                match parts.len() {
                    2 => {
                        let rport: u16 = parts[0].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid remote port: {}", parts[0]))
                        })?;
                        let lport: u16 = parts[1].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid local port: {}", parts[1]))
                        })?;
                        Ok(Self::remote(default_remote_host(), rport, lport))
                    }
                    3 => {
                        let rhost = parts[0].to_string();
                        let rport: u16 = parts[1].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid remote port: {}", parts[1]))
                        })?;
                        let lport: u16 = parts[2].parse().map_err(|_| {
                            Error::InvalidParams(format!("invalid local port: {}", parts[2]))
                        })?;
                        Ok(Self::remote(rhost, rport, lport))
                    }
                    _ => Err(Error::InvalidParams(format!(
                        "invalid remote forward spec: {spec}"
                    ))),
                }
            }
        }
    }
}

/// A named multi-tunnel preset (e.g., "dev-stack", "db-tunnel").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VaultPreset {
    pub name: String,
    pub target: String,
    pub forwards: Vec<VaultPresetForward>,
}

/// In-memory plaintext vault data.
#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct VaultData {
    #[serde(default)]
    pub hosts: Vec<VaultHost>,
    #[serde(default)]
    pub presets: Vec<VaultPreset>,
    #[serde(default)]
    pub credentials: HashMap<String, String>,
}

/// The encrypted envelope persisted to disk as JSON.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultEnvelope {
    pub version: u32,
    pub salt: String,
    pub nonce: String,
    pub ciphertext: String,
}

/// Status of the vault for IPC and CLI queries.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultStatus {
    pub path: String,
    pub initialized: bool,
    pub unlocked: bool,
    pub host_count: usize,
    pub preset_count: usize,
    pub credential_count: usize,
}

/// Manages vault encryption, disk persistence, and in-memory state.
pub struct VaultManager {
    path: PathBuf,
    inner: Mutex<VaultState>,
}

#[derive(Default)]
struct VaultState {
    unlocked_data: Option<VaultData>,
    cached_passphrase: Option<String>,
}

impl VaultManager {
    /// Create a manager targeting the default vault path (`$TERMAXAL_VAULT` or `~/.config/termaxal/vault.enc`).
    pub fn new_default() -> Self {
        Self::new(vault_path())
    }

    /// Create a manager targeting a specific file path.
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            inner: Mutex::new(VaultState::default()),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Check if the vault file exists on disk.
    pub fn is_initialized(&self) -> bool {
        self.path.is_file()
    }

    /// Check if the vault is currently unlocked in memory.
    pub fn is_unlocked(&self) -> bool {
        self.inner.lock().unwrap().unlocked_data.is_some()
    }

    /// Return status summary.
    pub fn status(&self) -> VaultStatus {
        let lock = self.inner.lock().unwrap();
        let (host_count, preset_count, credential_count) = match &lock.unlocked_data {
            Some(d) => (d.hosts.len(), d.presets.len(), d.credentials.len()),
            None => (0, 0, 0),
        };
        VaultStatus {
            path: self.path.display().to_string(),
            initialized: self.is_initialized(),
            unlocked: lock.unlocked_data.is_some(),
            host_count,
            preset_count,
            credential_count,
        }
    }

    /// Initialize a new encrypted vault with the given passphrase.
    pub fn init(&self, passphrase: &str) -> Result<()> {
        if passphrase.is_empty() {
            return Err(Error::InvalidParams(
                "vault passphrase cannot be empty".into(),
            ));
        }
        let data = VaultData::default();
        self.save_encrypted(&data, passphrase)?;
        let mut lock = self.inner.lock().unwrap();
        lock.unlocked_data = Some(data);
        lock.cached_passphrase = Some(passphrase.to_string());
        Ok(())
    }

    /// Unlock the vault using the passphrase.
    pub fn unlock(&self, passphrase: &str) -> Result<VaultData> {
        if !self.is_initialized() {
            return Err(Error::NotFound(format!(
                "vault not initialized at {}",
                self.path.display()
            )));
        }
        let envelope = self.read_envelope()?;
        let data = decrypt_envelope(&envelope, passphrase)?;
        let mut lock = self.inner.lock().unwrap();
        lock.unlocked_data = Some(data.clone());
        lock.cached_passphrase = Some(passphrase.to_string());
        Ok(data)
    }

    /// Lock the vault by wiping decrypted data and passphrase from memory.
    pub fn lock(&self) {
        let mut lock = self.inner.lock().unwrap();
        lock.unlocked_data = None;
        lock.cached_passphrase = None;
    }

    /// Get all vault data if unlocked.
    pub fn list(&self) -> Result<VaultData> {
        let lock = self.inner.lock().unwrap();
        lock.unlocked_data.clone().ok_or(Error::VaultLocked)
    }

    /// Add or update a host entry.
    pub fn add_host(&self, host: VaultHost) -> Result<()> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        if let Some(existing) = data.hosts.iter_mut().find(|h| h.alias == host.alias) {
            *existing = host;
        } else {
            data.hosts.push(host);
        }

        self.save_encrypted(data, &passphrase)
    }

    /// Add multiple host entries in an atomic batch. Returns the number of hosts added/updated.
    pub fn add_hosts(&self, hosts: Vec<VaultHost>) -> Result<usize> {
        let count = hosts.len();
        if count == 0 {
            return Ok(0);
        }
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        for host in hosts {
            if let Some(existing) = data.hosts.iter_mut().find(|h| h.alias == host.alias) {
                *existing = host;
            } else {
                data.hosts.push(host);
            }
        }

        self.save_encrypted(data, &passphrase)?;
        Ok(count)
    }

    /// Remove a host by alias. Returns true if removed.
    pub fn remove_host(&self, alias: &str) -> Result<bool> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        let before = data.hosts.len();
        data.hosts.retain(|h| h.alias != alias);
        let removed = data.hosts.len() < before;

        if removed {
            self.save_encrypted(data, &passphrase)?;
        }
        Ok(removed)
    }

    /// Add or update a preset.
    pub fn add_preset(&self, preset: VaultPreset) -> Result<()> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        if let Some(existing) = data.presets.iter_mut().find(|p| p.name == preset.name) {
            *existing = preset;
        } else {
            data.presets.push(preset);
        }

        self.save_encrypted(data, &passphrase)
    }

    /// Add multiple presets in an atomic batch. Returns the number of presets added/updated.
    pub fn add_presets(&self, presets: Vec<VaultPreset>) -> Result<usize> {
        let count = presets.len();
        if count == 0 {
            return Ok(0);
        }
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        for preset in presets {
            if let Some(existing) = data.presets.iter_mut().find(|p| p.name == preset.name) {
                *existing = preset;
            } else {
                data.presets.push(preset);
            }
        }

        self.save_encrypted(data, &passphrase)?;
        Ok(count)
    }

    /// Remove a preset by name. Returns true if removed.
    pub fn remove_preset(&self, name: &str) -> Result<bool> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        let before = data.presets.len();
        data.presets.retain(|p| p.name != name);
        let removed = data.presets.len() < before;

        if removed {
            self.save_encrypted(data, &passphrase)?;
        }
        Ok(removed)
    }

    /// Set a sensitive credential (e.g. host password, private key passphrase).
    pub fn set_credential(&self, key: &str, value: &str) -> Result<()> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        data.credentials.insert(key.to_string(), value.to_string());
        self.save_encrypted(data, &passphrase)
    }

    /// Get a sensitive credential.
    pub fn get_credential(&self, key: &str) -> Result<Option<String>> {
        let lock = self.inner.lock().unwrap();
        let data = lock.unlocked_data.as_ref().ok_or(Error::VaultLocked)?;
        Ok(data.credentials.get(key).cloned())
    }

    /// Remove a credential.
    pub fn remove_credential(&self, key: &str) -> Result<bool> {
        let mut lock = self.inner.lock().unwrap();
        let passphrase = lock.cached_passphrase.clone().ok_or(Error::VaultLocked)?;
        let data = lock.unlocked_data.as_mut().ok_or(Error::VaultLocked)?;

        let removed = data.credentials.remove(key).is_some();
        if removed {
            self.save_encrypted(data, &passphrase)?;
        }
        Ok(removed)
    }

    /// Change vault passphrase (re-encrypt with a new master key).
    pub fn change_passphrase(&self, old_passphrase: &str, new_passphrase: &str) -> Result<()> {
        if new_passphrase.is_empty() {
            return Err(Error::InvalidParams(
                "new passphrase cannot be empty".into(),
            ));
        }
        // First verify old passphrase by decrypting envelope
        let envelope = self.read_envelope()?;
        let data = decrypt_envelope(&envelope, old_passphrase)?;

        // Re-encrypt with new passphrase
        self.save_encrypted(&data, new_passphrase)?;

        let mut lock = self.inner.lock().unwrap();
        lock.unlocked_data = Some(data);
        lock.cached_passphrase = Some(new_passphrase.to_string());
        Ok(())
    }

    fn sync_config_path(&self) -> PathBuf {
        self.path.with_extension("sync.json")
    }

    /// Query current decentralized synchronization status.
    pub fn sync_status(&self) -> VaultSyncStatus {
        let conf_path = self.sync_config_path();
        if let Ok(bytes) = std::fs::read(&conf_path)
            && let Ok(st) = serde_json::from_slice::<VaultSyncStatus>(&bytes)
        {
            return st;
        }
        VaultSyncStatus::default()
    }

    /// Save new synchronization configuration.
    pub fn configure_sync(&self, config: VaultSyncConfig) -> Result<VaultSyncStatus> {
        let st = VaultSyncStatus {
            configured: true,
            config: Some(config),
            last_synced_at: None,
            last_error: None,
        };
        self.save_sync_status(&st)?;
        Ok(st)
    }

    fn save_sync_status(&self, st: &VaultSyncStatus) -> Result<()> {
        let conf_path = self.sync_config_path();
        if let Some(p) = conf_path.parent() {
            ensure_private_dir(p)?;
        }
        let json = serde_json::to_string_pretty(st)
            .map_err(|e| Error::Other(format!("failed to serialize sync status: {e}")))?;
        std::fs::write(&conf_path, json.as_bytes())?;
        Ok(())
    }

    /// Push local encrypted vault to configured remote backend.
    pub fn sync_push(&self) -> Result<()> {
        if !self.is_initialized() {
            return Err(Error::NotFound(format!(
                "vault not found at {}",
                self.path.display()
            )));
        }

        let mut st = self.sync_status();
        let cfg = st.config.as_ref().ok_or_else(|| {
            Error::InvalidParams(
                "remote sync has not been configured (run 'termaxal vault sync config')".into(),
            )
        })?;

        match cfg {
            VaultSyncConfig::File { destination_path } => {
                let dest = PathBuf::from(destination_path);
                if let Some(p) = dest.parent() {
                    let _ = std::fs::create_dir_all(p);
                }
                std::fs::copy(&self.path, &dest).map_err(|e| {
                    let err_msg = format!("failed to copy vault to file destination: {e}");
                    st.last_error = Some(err_msg.clone());
                    let _ = self.save_sync_status(&st);
                    Error::Other(err_msg)
                })?;
            }
            VaultSyncConfig::Git { remote_url, branch } => {
                let sync_dir = self.git_sync_dir();
                ensure_private_dir(&sync_dir)?;

                if !sync_dir.join(".git").exists() {
                    let clone_res = crate::proc::std_command("git")
                        .args(["clone", "--depth", "1", "-b", branch, remote_url, "."])
                        .current_dir(&sync_dir)
                        .output();

                    let failed = match clone_res {
                        Ok(out) => !out.status.success(),
                        Err(_) => true,
                    };

                    if failed {
                        let _ = crate::proc::std_command("git")
                            .args(["init"])
                            .current_dir(&sync_dir)
                            .output();
                        let _ = crate::proc::std_command("git")
                            .args(["checkout", "-b", branch])
                            .current_dir(&sync_dir)
                            .output();
                        let _ = crate::proc::std_command("git")
                            .args(["remote", "add", "origin", remote_url])
                            .current_dir(&sync_dir)
                            .output();
                    }
                }

                let target_file = sync_dir.join("vault.enc");
                std::fs::copy(&self.path, &target_file)?;

                let _ = crate::proc::std_command("git")
                    .args(["add", "vault.enc"])
                    .current_dir(&sync_dir)
                    .output();
                let _ = crate::proc::std_command("git")
                    .args([
                        "commit",
                        "-m",
                        &format!("sync: update encrypted vault [{}]", crate::now_unix()),
                    ])
                    .current_dir(&sync_dir)
                    .output();

                let push_out = crate::proc::std_command("git")
                    .args(["push", "-u", "origin", branch])
                    .current_dir(&sync_dir)
                    .output();

                if let Ok(out) = push_out
                    && !out.status.success()
                {
                    let stderr = String::from_utf8_lossy(&out.stderr);
                    let err_msg = format!("git push failed: {stderr}");
                    st.last_error = Some(err_msg.clone());
                    let _ = self.save_sync_status(&st);
                    return Err(Error::Other(err_msg));
                }
            }
        }

        st.last_synced_at = Some(crate::now_unix());
        st.last_error = None;
        self.save_sync_status(&st)?;
        Ok(())
    }

    /// Pull remote encrypted vault from configured backend.
    pub fn sync_pull(&self) -> Result<bool> {
        let mut st = self.sync_status();
        let cfg = st.config.as_ref().ok_or_else(|| {
            Error::InvalidParams(
                "remote sync has not been configured (run 'termaxal vault sync config')".into(),
            )
        })?;

        let updated = match cfg {
            VaultSyncConfig::File { destination_path } => {
                let dest = PathBuf::from(destination_path);
                if !dest.is_file() {
                    return Err(Error::NotFound(format!(
                        "remote file not found at {destination_path}"
                    )));
                }
                std::fs::copy(&dest, &self.path)?;
                true
            }
            VaultSyncConfig::Git { remote_url, branch } => {
                let sync_dir = self.git_sync_dir();
                ensure_private_dir(&sync_dir)?;

                if !sync_dir.join(".git").exists() {
                    let clone_res = crate::proc::std_command("git")
                        .args(["clone", "--depth", "1", "-b", branch, remote_url, "."])
                        .current_dir(&sync_dir)
                        .output();

                    if let Ok(out) = clone_res
                        && !out.status.success()
                    {
                        let stderr = String::from_utf8_lossy(&out.stderr);
                        return Err(Error::Other(format!("git clone failed: {stderr}")));
                    }
                } else {
                    let pull_res = crate::proc::std_command("git")
                        .args(["pull", "origin", branch])
                        .current_dir(&sync_dir)
                        .output();

                    if let Ok(out) = pull_res
                        && !out.status.success()
                    {
                        let stderr = String::from_utf8_lossy(&out.stderr);
                        return Err(Error::Other(format!("git pull failed: {stderr}")));
                    }
                }

                let sync_file = sync_dir.join("vault.enc");
                if sync_file.is_file() {
                    std::fs::copy(&sync_file, &self.path)?;
                    true
                } else {
                    false
                }
            }
        };

        st.last_synced_at = Some(crate::now_unix());
        st.last_error = None;
        self.save_sync_status(&st)?;

        let lock = self.inner.lock().unwrap();
        if let Some(passphrase) = lock.cached_passphrase.clone() {
            drop(lock);
            let _ = self.unlock(&passphrase);
        }

        Ok(updated)
    }

    fn git_sync_dir(&self) -> PathBuf {
        if let Some(d) = std::env::var_os("TERMAXAL_SYNC_DIR") {
            return PathBuf::from(d);
        }
        self.path
            .parent()
            .map(|p| p.join("git_sync"))
            .unwrap_or_else(|| {
                std::env::temp_dir().join(format!("termaxal-sync-{}", crate::paths::uid()))
            })
    }

    fn read_envelope(&self) -> Result<VaultEnvelope> {
        let bytes = std::fs::read(&self.path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                Error::NotFound(format!("vault file not found: {}", self.path.display()))
            } else {
                Error::Io(e)
            }
        })?;
        serde_json::from_slice(&bytes)
            .map_err(|e| Error::Other(format!("invalid vault format: {e}")))
    }

    fn save_encrypted(&self, data: &VaultData, passphrase: &str) -> Result<()> {
        let envelope = encrypt_data(data, passphrase)?;
        let json = serde_json::to_string_pretty(&envelope)
            .map_err(|e| Error::Other(format!("failed to serialize vault envelope: {e}")))?;

        if let Some(parent) = self.path.parent() {
            ensure_private_dir(parent)?;
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&self.path)?;
            file.write_all(json.as_bytes())?;
            file.flush()?;
        }

        #[cfg(not(unix))]
        {
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&self.path)?;
            file.write_all(json.as_bytes())?;
            file.flush()?;
        }

        Ok(())
    }
}

/// Derive a 32-byte symmetric key from a password and 16-byte salt using Argon2id.
fn derive_key(passphrase: &str, salt: &[u8]) -> Result<[u8; 32]> {
    let mut key = [0u8; 32];
    let argon2 = Argon2::default();
    argon2
        .hash_password_into(passphrase.as_bytes(), salt, &mut key)
        .map_err(|e| Error::Other(format!("Argon2 key derivation error: {e}")))?;
    Ok(key)
}

/// Encrypt plaintext `VaultData` into a serialized `VaultEnvelope`.
pub fn encrypt_data(data: &VaultData, passphrase: &str) -> Result<VaultEnvelope> {
    let mut salt = [0u8; 16];
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut salt);
    OsRng.fill_bytes(&mut nonce_bytes);

    let key = derive_key(passphrase, &salt)?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&key));
    let nonce = Nonce::from_slice(&nonce_bytes);

    let plaintext = serde_json::to_vec(data)
        .map_err(|e| Error::Other(format!("failed to serialize vault data: {e}")))?;

    let ciphertext = cipher
        .encrypt(nonce, plaintext.as_ref())
        .map_err(|e| Error::Other(format!("encryption failed: {e}")))?;

    let mut salt_buf = [0u8; 32];
    let salt_b64 = Base64::encode(&salt, &mut salt_buf)
        .map_err(|e| Error::Other(format!("base64 salt error: {e}")))?
        .to_string();

    let mut nonce_buf = [0u8; 24];
    let nonce_b64 = Base64::encode(&nonce_bytes, &mut nonce_buf)
        .map_err(|e| Error::Other(format!("base64 nonce error: {e}")))?
        .to_string();

    let ciphertext_b64 = {
        let mut buf = vec![0u8; Base64::encoded_len(&ciphertext)];
        Base64::encode(&ciphertext, &mut buf)
            .map_err(|e| Error::Other(format!("base64 ciphertext error: {e}")))?
            .to_string()
    };

    Ok(VaultEnvelope {
        version: VAULT_VERSION,
        salt: salt_b64,
        nonce: nonce_b64,
        ciphertext: ciphertext_b64,
    })
}

/// Decrypt a `VaultEnvelope` into `VaultData` using the provided passphrase.
pub fn decrypt_envelope(envelope: &VaultEnvelope, passphrase: &str) -> Result<VaultData> {
    let mut salt = [0u8; 16];
    Base64::decode(&envelope.salt, &mut salt).map_err(|_| Error::VaultAuthFailed)?;

    let mut nonce_bytes = [0u8; 12];
    Base64::decode(&envelope.nonce, &mut nonce_bytes).map_err(|_| Error::VaultAuthFailed)?;

    let mut ciphertext = vec![0u8; envelope.ciphertext.len()];
    let decoded_len = Base64::decode(&envelope.ciphertext, &mut ciphertext)
        .map_err(|_| Error::VaultAuthFailed)?
        .len();
    ciphertext.truncate(decoded_len);

    let key = derive_key(passphrase, &salt)?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&key));
    let nonce = Nonce::from_slice(&nonce_bytes);

    let plaintext = cipher
        .decrypt(nonce, ciphertext.as_ref())
        .map_err(|_| Error::VaultAuthFailed)?;

    serde_json::from_slice(&plaintext).map_err(|_| Error::VaultAuthFailed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_vault_roundtrip() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("test_vault.enc");
        let mgr = VaultManager::new(path);

        assert!(!mgr.is_initialized());
        assert!(!mgr.is_unlocked());

        // Init
        mgr.init("supersecret123").unwrap();
        assert!(mgr.is_initialized());
        assert!(mgr.is_unlocked());

        // Add Host
        let host = VaultHost {
            alias: "bastion".into(),
            hostname: "bastion.example.com".into(),
            port: 2222,
            user: Some("ubuntu".into()),
            identity_file: Some("/home/ubuntu/.ssh/id_ed25519".into()),
            tags: vec!["cloud".into(), "infra".into()],
        };
        mgr.add_host(host.clone()).unwrap();

        // Add Preset
        let preset = VaultPreset {
            name: "web-dev".into(),
            target: "bastion".into(),
            forwards: vec![
                VaultPresetForward::parse_spec(TunnelKind::Local, "8080:localhost:80").unwrap(),
                VaultPresetForward::parse_spec(TunnelKind::Dynamic, "1080").unwrap(),
            ],
        };
        mgr.add_preset(preset.clone()).unwrap();

        // Lock
        mgr.lock();
        assert!(!mgr.is_unlocked());
        assert!(mgr.list().is_err());

        // Unlock with wrong password
        assert!(mgr.unlock("wrongpassword").is_err());
        assert!(!mgr.is_unlocked());

        // Unlock with correct password
        let data = mgr.unlock("supersecret123").unwrap();
        assert_eq!(data.hosts.len(), 1);
        assert_eq!(data.hosts[0], host);
        assert_eq!(data.presets.len(), 1);
        assert_eq!(data.presets[0], preset);
    }

    #[test]
    fn test_vault_sync_file() {
        let dir = tempdir().unwrap();
        let local_path = dir.path().join("local_vault.enc");
        let remote_file = dir.path().join("remote_backup.enc");

        let mgr = VaultManager::new(local_path.clone());
        mgr.init("synctest123").unwrap();

        let host = VaultHost {
            alias: "synchost".into(),
            hostname: "1.2.3.4".into(),
            port: 22,
            user: None,
            identity_file: None,
            tags: vec![],
        };
        mgr.add_host(host.clone()).unwrap();

        // Configure sync to remote file
        let cfg = VaultSyncConfig::File {
            destination_path: remote_file.to_str().unwrap().into(),
        };
        let status = mgr.configure_sync(cfg).unwrap();
        assert!(status.configured);

        // Push
        mgr.sync_push().unwrap();
        assert!(remote_file.is_file());

        // Now simulate machine B pulling the vault into a fresh local directory
        let dir_b = tempdir().unwrap();
        let machine_b_vault = dir_b.path().join("machine_b_vault.enc");
        let mgr_b = VaultManager::new(machine_b_vault.clone());

        assert!(!mgr_b.is_initialized());
        mgr_b
            .configure_sync(VaultSyncConfig::File {
                destination_path: remote_file.to_str().unwrap().into(),
            })
            .unwrap();

        assert!(mgr_b.sync_pull().unwrap());
        assert!(mgr_b.is_initialized());

        let data_b = mgr_b.unlock("synctest123").unwrap();
        assert_eq!(data_b.hosts.len(), 1);
        assert_eq!(data_b.hosts[0].alias, "synchost");
    }

    #[test]
    fn parse_spec_local_forms() {
        let f = VaultPresetForward::parse_spec(TunnelKind::Local, "8080").unwrap();
        assert_eq!((f.local_port, f.remote_port), (Some(8080), 8080));
        assert_eq!(f.bind, default_bind());
        let f = VaultPresetForward::parse_spec(TunnelKind::Local, "8080:80").unwrap();
        assert_eq!((f.local_port, f.remote_port), (Some(8080), 80));
        assert_eq!(f.remote_host, default_remote_host());
        let f = VaultPresetForward::parse_spec(TunnelKind::Local, "8080:db:5432").unwrap();
        assert_eq!((f.remote_host.as_str(), f.remote_port), ("db", 5432));
        let f = VaultPresetForward::parse_spec(TunnelKind::Local, "0.0.0.0:8080:db:5432").unwrap();
        assert_eq!(f.bind, "0.0.0.0");
        assert_eq!(f.local_port, Some(8080));
        assert_eq!(f.kind, TunnelKind::Local);
    }

    #[test]
    fn parse_spec_remote_and_dynamic_forms() {
        let f = VaultPresetForward::parse_spec(TunnelKind::Remote, "9000:3000").unwrap();
        assert_eq!((f.remote_port, f.local_port), (9000, Some(3000)));
        let f = VaultPresetForward::parse_spec(TunnelKind::Remote, "rh:9000:3000").unwrap();
        assert_eq!(f.remote_host, "rh");
        let f = VaultPresetForward::parse_spec(TunnelKind::Dynamic, "1080").unwrap();
        assert_eq!(f.kind, TunnelKind::Dynamic);
        assert_eq!(f.local_port, Some(1080));
        assert_eq!(f.remote_port, 0);
    }

    #[test]
    fn parse_spec_rejects_bad_input() {
        for (k, s) in [
            (TunnelKind::Local, ""),
            (TunnelKind::Local, "abc"),
            (TunnelKind::Local, "70000"),
            (TunnelKind::Local, "1:2:3:4:5"),
            (TunnelKind::Local, "1:h:x"),
            (TunnelKind::Remote, "9000"),
            (TunnelKind::Remote, "a:b"),
            (TunnelKind::Remote, "1:2:3:4"),
            (TunnelKind::Dynamic, "x"),
            (TunnelKind::Dynamic, "1:2"),
        ] {
            assert!(
                matches!(
                    VaultPresetForward::parse_spec(k, s),
                    Err(Error::InvalidParams(_))
                ),
                "{k:?} {s:?} should be InvalidParams"
            );
        }
    }

    fn host(alias: &str, hostname: &str) -> VaultHost {
        VaultHost {
            alias: alias.into(),
            hostname: hostname.into(),
            port: 22,
            user: None,
            identity_file: None,
            tags: vec![],
        }
    }

    #[test]
    fn crud_requires_unlock_and_upserts() {
        let dir = tempdir().unwrap();
        let mgr = VaultManager::new(dir.path().join("v.enc"));
        mgr.init("pw-pw-pw-1").unwrap();
        mgr.lock();
        assert!(matches!(
            mgr.add_host(host("a", "h")),
            Err(Error::VaultLocked)
        ));
        assert!(matches!(
            mgr.set_credential("k", "v"),
            Err(Error::VaultLocked)
        ));
        assert!(matches!(mgr.get_credential("k"), Err(Error::VaultLocked)));
        assert!(matches!(mgr.remove_host("a"), Err(Error::VaultLocked)));
        mgr.unlock("pw-pw-pw-1").unwrap();

        assert_eq!(mgr.add_hosts(vec![]).unwrap(), 0);
        mgr.add_host(host("a", "one")).unwrap();
        mgr.add_host(host("a", "two")).unwrap(); // upsert
        assert_eq!(
            mgr.add_hosts(vec![host("a", "three"), host("b", "b")])
                .unwrap(),
            2
        );
        let d = mgr.list().unwrap();
        assert_eq!(d.hosts.len(), 2);
        assert_eq!(d.hosts[0].hostname, "three");
        assert!(mgr.remove_host("a").unwrap());
        assert!(!mgr.remove_host("a").unwrap());

        let p = |t: &str| VaultPreset {
            name: "p".into(),
            target: t.into(),
            forwards: vec![],
        };
        mgr.add_preset(p("x")).unwrap();
        assert_eq!(mgr.add_presets(vec![p("y")]).unwrap(), 1);
        assert_eq!(mgr.list().unwrap().presets.len(), 1);
        assert_eq!(mgr.list().unwrap().presets[0].target, "y");
        assert!(mgr.remove_preset("p").unwrap());
        assert!(!mgr.remove_preset("p").unwrap());

        mgr.set_credential("k", "v").unwrap();
        assert_eq!(mgr.get_credential("k").unwrap().as_deref(), Some("v"));
        assert_eq!(mgr.get_credential("nope").unwrap(), None);
        assert!(mgr.remove_credential("k").unwrap());
        assert!(!mgr.remove_credential("k").unwrap());

        // Persisted state survives lock/unlock.
        mgr.lock();
        let d = mgr.unlock("pw-pw-pw-1").unwrap();
        assert_eq!(d.hosts.len(), 1);
        assert_eq!(d.hosts[0].alias, "b");
        assert!(d.presets.is_empty() && d.credentials.is_empty());
    }

    #[test]
    fn encrypt_decrypt_roundtrip_and_wrong_passphrase() {
        let mut d = VaultData::default();
        d.credentials.insert("k".into(), "v".into());
        let env = encrypt_data(&d, "right-pass").unwrap();
        assert_eq!(decrypt_envelope(&env, "right-pass").unwrap(), d);
        assert!(decrypt_envelope(&env, "wrong-pass").is_err());
        // Fresh salt/nonce per encryption.
        let env2 = encrypt_data(&d, "right-pass").unwrap();
        assert_ne!(env.salt, env2.salt);
        assert_ne!(env.ciphertext, env2.ciphertext);
    }

    #[test]
    fn serde_defaults_for_sparse_host_and_sync_config() {
        let h: VaultHost = serde_json::from_str(r#"{"alias":"a","hostname":"h"}"#).unwrap();
        assert_eq!(h.port, 22);
        assert!(h.user.is_none() && h.identity_file.is_none() && h.tags.is_empty());
        // Optional/empty fields are omitted when serializing.
        let v = serde_json::to_value(&h).unwrap();
        assert_eq!(v, serde_json::json!({"alias":"a","hostname":"h","port":22}));

        let g: VaultSyncConfig =
            serde_json::from_str(r#"{"type":"git","remote_url":"u"}"#).unwrap();
        assert_eq!(
            g,
            VaultSyncConfig::Git {
                remote_url: "u".into(),
                branch: "main".into()
            }
        );
        let f: VaultSyncConfig =
            serde_json::from_str(r#"{"type":"file","destination_path":"/x"}"#).unwrap();
        assert_eq!(
            f,
            VaultSyncConfig::File {
                destination_path: "/x".into()
            }
        );
        assert!(serde_json::from_str::<VaultSyncConfig>(r#"{"type":"ftp"}"#).is_err());
    }
}
