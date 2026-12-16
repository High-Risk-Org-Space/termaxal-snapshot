// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Secure SSH Key Pair Management and Public Key Export / Distribution.
//!
//! Provides cryptographic key pair generation (Ed25519, RSA, ECDSA),
//! secure filesystem storage with mode 0600 permissions, key enumeration,
//! and standard OpenSSH public key formatting for distribution (`authorized_keys`, `ssh-copy-id`).

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

use russh::keys::ssh_key::{self, Algorithm, HashAlg, LineEnding, PrivateKey, PublicKey};

use crate::error::{Error, Result};
use crate::paths::ensure_private_dir;
use crate::target::home_dir;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshKeyInfo {
    pub name: String,
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pub_path: Option<String>,
    pub algorithm: String,
    pub comment: String,
    pub public_key: String,
    pub fingerprint: String,
    pub has_passphrase: bool,
    #[serde(default)]
    pub is_unencrypted: bool,
    #[serde(default)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct KeyGenParams {
    /// "ed25519" (default, recommended), "rsa" (3072-bit), or "ecdsa" (P-256)
    #[serde(default)]
    pub algorithm: Option<String>,
    /// Filename without extension, e.g. "id_ed25519" or "id_termaxal"
    #[serde(default)]
    pub name: Option<String>,
    /// Key comment (e.g. "user@hostname" or "termaxal-desktop")
    #[serde(default)]
    pub comment: Option<String>,
    /// Optional passphrase for encrypting the private key
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub passphrase: Option<String>,
    /// Whether to write key to disk (default true)
    #[serde(default = "default_true")]
    pub save_to_disk: bool,
    /// Custom target directory (default `~/.ssh`)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<String>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeyGenResult {
    pub key: SshKeyInfo,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub private_key_pem: Option<String>,
    pub authorized_keys_line: String,
    pub distribution_cmd: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeyExportParams {
    pub name_or_path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeyExportResult {
    pub name: String,
    pub algorithm: String,
    pub comment: String,
    pub fingerprint: String,
    pub public_key: String,
    pub authorized_keys_line: String,
    pub install_script: String,
    pub ssh_copy_id_cmd: String,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct KeyInstallParams {
    /// Target host: `alias` from ~/.ssh/config or `[user@]host[:port]`
    pub host: String,
    /// Ephemeral one-time SSH password used only to install the public key.
    /// Never logged or persisted.
    pub password: String,
    /// Existing key name or path (e.g. `"id_ed25519"` or `"/home/user/.ssh/id_ed25519"`).
    /// When omitted, uses the first preferred existing key in `~/.ssh`, or generates
    /// a new Ed25519 key if `generate_if_missing` is true.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_name_or_path: Option<String>,
    /// Generate a fresh Ed25519 key pair in `~/.ssh` when no existing key is found
    /// (or when `force_generate` is true).
    #[serde(default = "default_true")]
    pub generate_if_missing: bool,
    /// Always generate a new Ed25519 key pair instead of reusing an existing one.
    #[serde(default)]
    pub force_generate: bool,
    /// Optional passphrase to encrypt a newly generated private key (or unlock an
    /// existing key during post-install verification).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_passphrase: Option<String>,
    /// SHA256 fingerprint the user approved for an unknown host key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trust_host_key: Option<String>,
}

impl std::fmt::Debug for KeyInstallParams {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("KeyInstallParams")
            .field("host", &self.host)
            .field("password", &"<redacted>")
            .field("key_name_or_path", &self.key_name_or_path)
            .field("generate_if_missing", &self.generate_if_missing)
            .field("force_generate", &self.force_generate)
            .field(
                "key_passphrase",
                &self.key_passphrase.as_ref().map(|_| "<redacted>"),
            )
            .field("trust_host_key", &self.trust_host_key)
            .finish()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeyInstallResult {
    pub host: String,
    pub user: String,
    pub key_name: String,
    pub key_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pub_path: Option<String>,
    pub fingerprint: String,
    pub generated_new_key: bool,
    pub already_installed: bool,
    pub verified: bool,
}

/// Returns default `~/.ssh` directory.
pub fn default_ssh_dir() -> PathBuf {
    home_dir()
        .map(|h| h.join(".ssh"))
        .unwrap_or_else(|| PathBuf::from(".ssh"))
}

/// Inspects a private key on disk to check if it has a passphrase, is unencrypted,
/// and check for any security standards issues (e.g. file permissions).
pub fn check_key_encryption(priv_path: &Path) -> (bool, bool, Vec<String>) {
    let mut warnings = Vec::new();
    if !priv_path.is_file() {
        return (false, false, warnings);
    }

    let bytes = match fs::read(priv_path) {
        Ok(b) => b,
        Err(_) => return (false, false, warnings),
    };

    // Check file permissions on Unix (standard for private keys is 0600 or 0400)
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(meta) = fs::metadata(priv_path) {
            let mode = meta.permissions().mode() & 0o777;
            if mode != 0o600 && mode != 0o400 {
                warnings.push(format!(
                    "Insecure key file permissions: 0{:o} (expected 0600)",
                    mode
                ));
            }
        }
    }

    // Try parsing as ssh_key::PrivateKey
    if let Ok(pk) = PrivateKey::read_openssh_file(priv_path)
        .or_else(|_| PrivateKey::from_openssh(&bytes))
        .or_else(|_| PrivateKey::from_bytes(&bytes))
    {
        let is_enc = pk.is_encrypted();
        if !is_enc {
            warnings.push(
                "Private key is stored unencrypted without a passphrase (encryption-free)".into(),
            );
        }
        return (is_enc, !is_enc, warnings);
    }

    // Fallback text check
    let text = String::from_utf8_lossy(&bytes);
    let is_enc = text.contains("ENCRYPTED")
        || text.contains("Proc-Type: 4,ENCRYPTED")
        || text.contains("aes256-cbc")
        || text.contains("aes256-ctr")
        || text.contains("bcrypt");

    let is_unenc = !is_enc && (text.contains("PRIVATE KEY") || text.starts_with("openssh-key-v1"));
    if is_unenc {
        warnings.push(
            "Private key is stored unencrypted without a passphrase (encryption-free)".into(),
        );
    }

    (is_enc, is_unenc, warnings)
}

/// Enumerate private/public key pairs in `~/.ssh`.
pub fn list_keys(dir_opt: Option<&Path>) -> Result<Vec<SshKeyInfo>> {
    let dir = dir_opt.map(PathBuf::from).unwrap_or_else(default_ssh_dir);
    if !dir.exists() {
        return Ok(Vec::new());
    }

    let mut keys = Vec::new();
    let entries = match fs::read_dir(&dir) {
        Ok(e) => e,
        Err(_) => return Ok(Vec::new()),
    };

    let dir_entries: Vec<_> = entries.flatten().collect();

    // 1. First pass: find public keys ending in .pub and match with private keys
    for entry in &dir_entries {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }

        let file_name = match path.file_name().and_then(|n| n.to_str()) {
            Some(n) => n,
            None => continue,
        };

        if let Some(base_name) = file_name.strip_suffix(".pub") {
            let priv_path = dir.join(base_name);
            let pub_path = path.clone();

            if let Ok(content) = fs::read_to_string(&pub_path)
                && let Ok(pubkey) = PublicKey::from_openssh(&content)
            {
                let fp = pubkey.fingerprint(HashAlg::Sha256).to_string();
                let algo_str = match pubkey.algorithm() {
                    Algorithm::Ed25519 => "ED25519".into(),
                    Algorithm::Rsa { .. } => "RSA".into(),
                    Algorithm::Ecdsa { curve } => format!("ECDSA-{:?}", curve).to_uppercase(),
                    _ => format!("{:?}", pubkey.algorithm()),
                };

                let (has_pass, is_unenc, warnings) = check_key_encryption(&priv_path);

                keys.push(SshKeyInfo {
                    name: base_name.to_string(),
                    path: priv_path.to_string_lossy().to_string(),
                    pub_path: Some(pub_path.to_string_lossy().to_string()),
                    algorithm: algo_str,
                    comment: pubkey.comment().to_string(),
                    public_key: content.trim().to_string(),
                    fingerprint: fp,
                    has_passphrase: has_pass,
                    is_unencrypted: is_unenc,
                    warnings,
                });
            }
        }
    }

    // 2. Second pass: find standalone private keys without .pub files
    for entry in &dir_entries {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }

        let file_name = match path.file_name().and_then(|n| n.to_str()) {
            Some(n) => n,
            None => continue,
        };

        if file_name.ends_with(".pub")
            || file_name == "config"
            || file_name.starts_with("known_hosts")
            || file_name.starts_with("authorized_keys")
        {
            continue;
        }

        if keys.iter().any(|k| k.name == file_name) {
            continue;
        }

        let (has_pass, is_unenc, warnings) = check_key_encryption(&path);
        let mut algo_str = if file_name.contains("ed25519") {
            "ED25519".into()
        } else if file_name.contains("rsa") {
            "RSA".into()
        } else if file_name.contains("ecdsa") {
            "ECDSA".into()
        } else {
            "SSH-KEY".into()
        };
        let mut pub_key_str = String::new();
        let mut fp = String::new();
        let mut comment = String::new();

        if let Ok(bytes) = fs::read(&path)
            && let Ok(pk) = PrivateKey::from_bytes(&bytes)
        {
            let pubkey = pk.public_key();
            pub_key_str = pubkey.to_openssh().unwrap_or_default();
            fp = pubkey.fingerprint(HashAlg::Sha256).to_string();
            comment = pubkey.comment().to_string();
            algo_str = match pubkey.algorithm() {
                Algorithm::Ed25519 => "ED25519".into(),
                Algorithm::Rsa { .. } => "RSA".into(),
                Algorithm::Ecdsa { curve } => format!("ECDSA-{:?}", curve).to_uppercase(),
                _ => format!("{:?}", pubkey.algorithm()),
            };
        }

        keys.push(SshKeyInfo {
            name: file_name.to_string(),
            path: path.to_string_lossy().to_string(),
            pub_path: None,
            algorithm: algo_str,
            comment,
            public_key: pub_key_str,
            fingerprint: fp,
            has_passphrase: has_pass,
            is_unencrypted: is_unenc,
            warnings,
        });
    }

    // Sort by name
    keys.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(keys)
}

/// Generates a new SSH key pair securely.
pub fn generate_key_pair(params: KeyGenParams) -> Result<KeyGenResult> {
    let algo_choice = params
        .algorithm
        .as_deref()
        .unwrap_or("ed25519")
        .to_lowercase();

    let (algorithm, default_filename) = match algo_choice.as_str() {
        "ed25519" => (Algorithm::Ed25519, "id_ed25519"),
        "rsa" => (Algorithm::Rsa { hash: None }, "id_rsa"),
        "ecdsa" => (
            Algorithm::Ecdsa {
                curve: ssh_key::EcdsaCurve::NistP256,
            },
            "id_ecdsa",
        ),
        other => {
            return Err(Error::InvalidParams(format!(
                "Unsupported key algorithm '{other}'. Supported: ed25519, rsa, ecdsa"
            )));
        }
    };

    let mut rng = rand::rng();
    let mut privkey = PrivateKey::random(&mut rng, algorithm.clone())
        .map_err(|e| Error::InvalidParams(format!("Failed to generate key pair: {e}")))?;

    // Set comment
    let comment = params.comment.clone().unwrap_or_else(|| {
        let user = std::env::var("USER").unwrap_or_else(|_| "termaxal".into());
        format!("{user}@termaxal")
    });
    privkey.set_comment(&*comment);

    let pubkey = privkey.public_key();
    let pub_str = pubkey
        .to_openssh()
        .map_err(|e| Error::InvalidParams(format!("Failed to encode public key: {e}")))?;
    let fp = pubkey.fingerprint(HashAlg::Sha256).to_string();

    let privkey = if let Some(passphrase) = params.passphrase.as_deref().filter(|p| !p.is_empty()) {
        privkey.encrypt(&mut rng, passphrase).map_err(|e| {
            Error::InvalidParams(format!(
                "Failed to encrypt private key with passphrase: {e}"
            ))
        })?
    } else {
        privkey
    };

    let priv_str = privkey
        .to_openssh(LineEnding::LF)
        .map_err(|e| Error::InvalidParams(format!("Failed to encode private key: {e}")))?;

    let name = params
        .name
        .clone()
        .unwrap_or_else(|| default_filename.to_string());

    let (priv_path_str, pub_path_str) = if params.save_to_disk {
        let target_dir = params
            .directory
            .map(PathBuf::from)
            .unwrap_or_else(default_ssh_dir);

        ensure_private_dir(&target_dir)?;

        let priv_path = target_dir.join(&name);
        let pub_path = target_dir.join(format!("{name}.pub"));

        // Write private key with 0600 permissions
        write_secure_file(&priv_path, priv_str.as_str().as_bytes(), 0o600)?;

        // Write public key with 0644 permissions
        let pub_with_newline = format!("{}\n", pub_str.trim());
        write_secure_file(&pub_path, pub_with_newline.as_bytes(), 0o644)?;

        (
            priv_path.to_string_lossy().to_string(),
            Some(pub_path.to_string_lossy().to_string()),
        )
    } else {
        (format!("memory://{name}"), None)
    };

    let algo_display = match algorithm {
        Algorithm::Ed25519 => "ED25519",
        Algorithm::Rsa { .. } => "RSA",
        Algorithm::Ecdsa { .. } => "ECDSA",
        _ => "UNKNOWN",
    };

    let pub_line = pub_str.trim().to_string();
    let dist_cmd = format!(
        "ssh-copy-id -i {} <remote_user>@<remote_host>",
        pub_path_str
            .as_deref()
            .unwrap_or(&format!("~/.ssh/{name}.pub"))
    );

    let key_info = SshKeyInfo {
        name,
        path: priv_path_str,
        pub_path: pub_path_str,
        algorithm: algo_display.into(),
        comment,
        public_key: pub_line.clone(),
        fingerprint: fp,
        has_passphrase: params.passphrase.is_some(),
        is_unencrypted: params.passphrase.is_none(),
        warnings: if params.passphrase.is_none() {
            vec!["Private key is stored unencrypted without a passphrase (encryption-free)".into()]
        } else {
            Vec::new()
        },
    };

    Ok(KeyGenResult {
        key: key_info,
        private_key_pem: Some(priv_str.as_str().to_string()),
        authorized_keys_line: pub_line,
        distribution_cmd: dist_cmd,
    })
}

/// Exports an existing or named public key for distribution.
pub fn export_key(name_or_path: &str) -> Result<KeyExportResult> {
    let p = PathBuf::from(name_or_path);
    let pub_path = if p.exists() {
        if p.extension().is_some_and(|ext| ext == "pub") {
            p
        } else {
            p.with_extension("pub")
        }
    } else {
        // Look in ~/.ssh
        let candidate = default_ssh_dir().join(name_or_path);
        if candidate.exists() {
            if candidate.extension().is_some_and(|ext| ext == "pub") {
                candidate
            } else {
                candidate.with_extension("pub")
            }
        } else {
            let candidate_pub = default_ssh_dir().join(format!("{name_or_path}.pub"));
            if candidate_pub.exists() {
                candidate_pub
            } else {
                return Err(Error::NotFound(format!(
                    "SSH key not found: {name_or_path}"
                )));
            }
        }
    };

    if !pub_path.exists() {
        return Err(Error::NotFound(format!(
            "Public key file not found: {}",
            pub_path.display()
        )));
    }

    let content = fs::read_to_string(&pub_path)?;

    let pubkey = PublicKey::from_openssh(&content)
        .map_err(|e| Error::InvalidParams(format!("Failed to parse public key: {e}")))?;

    let name = pub_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("key")
        .to_string();

    let fp = pubkey.fingerprint(HashAlg::Sha256).to_string();
    let algo_display = match pubkey.algorithm() {
        Algorithm::Ed25519 => "ED25519",
        Algorithm::Rsa { .. } => "RSA",
        Algorithm::Ecdsa { curve } => match curve {
            ssh_key::EcdsaCurve::NistP256 => "ECDSA-P256",
            ssh_key::EcdsaCurve::NistP384 => "ECDSA-P384",
            ssh_key::EcdsaCurve::NistP521 => "ECDSA-P521",
        },
        _ => "OTHER",
    };

    let pub_line = content.trim().to_string();
    let script = format!(
        "echo \"{pub_line}\" >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    );
    let copy_cmd = format!("ssh-copy-id -i {} user@host", pub_path.display());

    Ok(KeyExportResult {
        name,
        algorithm: algo_display.into(),
        comment: pubkey.comment().to_string(),
        fingerprint: fp,
        public_key: pub_line.clone(),
        authorized_keys_line: pub_line,
        install_script: script,
        ssh_copy_id_cmd: copy_cmd,
    })
}

/// Validates an OpenSSH public key line and returns `(normalized_line, type_and_blob)`.
/// Rejects embedded newlines or control characters and ensures the key parses cleanly.
pub fn validate_openssh_public_key(pub_line: &str) -> Result<(String, String)> {
    let trimmed = pub_line.trim();
    if trimmed.is_empty()
        || trimmed.contains('\n')
        || trimmed.contains('\r')
        || trimmed.contains('\0')
    {
        return Err(Error::InvalidParams(
            "Invalid SSH public key: must be a single non-empty line".into(),
        ));
    }
    let pubkey = PublicKey::from_openssh(trimmed)
        .map_err(|e| Error::InvalidParams(format!("Invalid SSH public key: {e}")))?;
    let normalized = pubkey
        .to_openssh()
        .map_err(|e| Error::InvalidParams(format!("Failed to normalize SSH public key: {e}")))?;
    let mut parts = normalized.split_whitespace();
    let key_type = parts
        .next()
        .ok_or_else(|| Error::InvalidParams("Missing key type in public key".into()))?;
    let key_blob = parts
        .next()
        .ok_or_else(|| Error::InvalidParams("Missing key data in public key".into()))?;
    Ok((normalized.clone(), format!("{key_type} {key_blob}")))
}

/// Resolves an existing local SSH key (either explicitly named/pathed or by
/// choosing the preferred default key in `ssh_dir`).
pub fn resolve_existing_key(
    key_name_or_path: Option<&str>,
    ssh_dir: Option<&Path>,
) -> Result<Option<SshKeyInfo>> {
    let dir = ssh_dir.map(PathBuf::from).unwrap_or_else(default_ssh_dir);

    if let Some(raw) = key_name_or_path.map(str::trim).filter(|s| !s.is_empty()) {
        // First try matching against keys enumerated in `dir`
        let listed = list_keys(Some(&dir))?;
        let raw_expanded = crate::target::expand_tilde(Path::new(raw));
        let raw_str = raw_expanded.to_string_lossy();
        let raw_no_pub = raw_str.strip_suffix(".pub").unwrap_or(&raw_str);
        if let Some(found) = listed.into_iter().find(|k| {
            k.name == raw
                || format!("{}.pub", k.name) == raw
                || k.path == raw
                || k.path == raw_no_pub
                || k.pub_path.as_deref() == Some(raw)
                || k.pub_path.as_deref() == Some(raw_str.as_ref())
        }) {
            if found.public_key.is_empty() {
                return Err(Error::InvalidParams(format!(
                    "SSH key '{}' does not have a readable public key (.pub file missing)",
                    found.name
                )));
            }
            return Ok(Some(found));
        }

        // Fall back to explicit path outside `~/.ssh`
        let priv_path = if raw_expanded.extension().is_some_and(|ext| ext == "pub") {
            raw_expanded.with_extension("")
        } else {
            raw_expanded.clone()
        };
        let pub_path = if raw_expanded.extension().is_some_and(|ext| ext == "pub") {
            raw_expanded
        } else {
            PathBuf::from(format!("{}.pub", priv_path.display()))
        };
        if !pub_path.is_file() {
            return Err(Error::NotFound(format!("SSH public key: {raw}")));
        }
        let content = fs::read_to_string(&pub_path)?;
        let pubkey = PublicKey::from_openssh(&content)
            .map_err(|e| Error::InvalidParams(format!("Failed to parse public key: {e}")))?;
        let fp = pubkey.fingerprint(HashAlg::Sha256).to_string();
        let algo_str = match pubkey.algorithm() {
            Algorithm::Ed25519 => "ED25519".into(),
            Algorithm::Rsa { .. } => "RSA".into(),
            Algorithm::Ecdsa { curve } => format!("ECDSA-{:?}", curve).to_uppercase(),
            _ => format!("{:?}", pubkey.algorithm()),
        };
        let name = priv_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("key")
            .to_string();
        let (has_pass, is_unenc, warnings) = check_key_encryption(&priv_path);
        return Ok(Some(SshKeyInfo {
            name,
            path: priv_path.to_string_lossy().to_string(),
            pub_path: Some(pub_path.to_string_lossy().to_string()),
            algorithm: algo_str,
            comment: pubkey.comment().to_string(),
            public_key: content.trim().to_string(),
            fingerprint: fp,
            has_passphrase: has_pass,
            is_unencrypted: is_unenc,
            warnings,
        }));
    }

    // No explicit key specified: pick best usable key from `dir`
    let listed = list_keys(Some(&dir))?;
    let usable: Vec<SshKeyInfo> = listed
        .into_iter()
        .filter(|k| !k.public_key.is_empty() && Path::new(&k.path).is_file())
        .collect();
    for preferred in ["id_ed25519", "id_ecdsa", "id_rsa"] {
        if let Some(k) = usable.iter().find(|k| k.name == preferred) {
            return Ok(Some(k.clone()));
        }
    }
    Ok(usable.into_iter().next())
}

/// Picks a non-colliding filename for a newly generated Ed25519 key in `ssh_dir`.
pub fn choose_new_key_name(ssh_dir: &Path) -> String {
    if !ssh_dir.join("id_ed25519").exists() && !ssh_dir.join("id_ed25519.pub").exists() {
        return "id_ed25519".to_string();
    }
    if !ssh_dir.join("id_termaxal_ed25519").exists()
        && !ssh_dir.join("id_termaxal_ed25519.pub").exists()
    {
        return "id_termaxal_ed25519".to_string();
    }
    for n in 2..=99 {
        let candidate = format!("id_termaxal_ed25519_{n}");
        if !ssh_dir.join(&candidate).exists() && !ssh_dir.join(format!("{candidate}.pub")).exists()
        {
            return candidate;
        }
    }
    format!("id_termaxal_ed25519_{}", crate::now_unix())
}

/// Securely writes a file with specific UNIX permissions (e.g. 0600 or 0644).
fn write_secure_file(path: &Path, data: &[u8], _mode: u32) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true).mode(_mode);
        let mut f = opts.open(path)?;
        use std::io::Write;
        f.write_all(data)?;
    }
    #[cfg(not(unix))]
    {
        fs::write(path, data)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_generate_and_export_ed25519() {
        let temp_dir = tempfile::tempdir().unwrap();
        let params = KeyGenParams {
            algorithm: Some("ed25519".into()),
            name: Some("test_id".into()),
            comment: Some("tester@unit".into()),
            passphrase: None,
            save_to_disk: true,
            directory: Some(temp_dir.path().to_string_lossy().to_string()),
        };

        let result = generate_key_pair(params).unwrap();
        assert_eq!(result.key.name, "test_id");
        assert_eq!(result.key.algorithm, "ED25519");
        assert_eq!(result.key.comment, "tester@unit");
        assert!(result.authorized_keys_line.starts_with("ssh-ed25519 "));
        assert!(result.key.fingerprint.starts_with("SHA256:"));

        // Test export
        let exported = export_key(&result.key.pub_path.unwrap()).unwrap();
        assert_eq!(exported.name, "test_id");
        assert_eq!(exported.algorithm, "ED25519");
        assert_eq!(exported.comment, "tester@unit");
        assert_eq!(exported.public_key, result.authorized_keys_line);
        assert!(exported.install_script.contains("authorized_keys"));

        // Test list
        let listed = list_keys(Some(temp_dir.path())).unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].name, "test_id");
    }

    #[test]
    fn test_check_key_encryption_unencrypted_and_encrypted() {
        let temp_dir = tempfile::tempdir().unwrap();

        // 1. Generate unencrypted key
        let unenc_params = KeyGenParams {
            algorithm: Some("ed25519".into()),
            name: Some("id_unencrypted".into()),
            comment: Some("unenc@test".into()),
            passphrase: None,
            save_to_disk: true,
            directory: Some(temp_dir.path().to_string_lossy().to_string()),
        };
        let unenc_res = generate_key_pair(unenc_params).unwrap();
        assert!(unenc_res.key.is_unencrypted);
        assert!(!unenc_res.key.has_passphrase);
        assert!(!unenc_res.key.warnings.is_empty());

        // 2. Generate encrypted key
        let enc_params = KeyGenParams {
            algorithm: Some("ed25519".into()),
            name: Some("id_encrypted".into()),
            comment: Some("enc@test".into()),
            passphrase: Some("supersecret123".into()),
            save_to_disk: true,
            directory: Some(temp_dir.path().to_string_lossy().to_string()),
        };
        let enc_res = generate_key_pair(enc_params).unwrap();
        assert!(!enc_res.key.is_unencrypted);
        assert!(enc_res.key.has_passphrase);

        // Verify check_key_encryption directly
        let priv_path = temp_dir.path().join("id_encrypted");
        let (has_pw, is_unenc, _) = check_key_encryption(&priv_path);
        assert!(has_pw);
        assert!(!is_unenc);
    }

    fn make_key(dir: &Path, name: &str) -> KeyGenResult {
        generate_key_pair(KeyGenParams {
            algorithm: Some("ed25519".into()),
            name: Some(name.into()),
            comment: Some(format!("{name}@test")),
            passphrase: None,
            save_to_disk: true,
            directory: Some(dir.to_string_lossy().to_string()),
        })
        .unwrap()
    }

    #[test]
    fn choose_new_key_name_avoids_collisions() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path();
        assert_eq!(choose_new_key_name(d), "id_ed25519");
        // A lone .pub also counts as taken.
        fs::write(d.join("id_ed25519.pub"), "x").unwrap();
        assert_eq!(choose_new_key_name(d), "id_termaxal_ed25519");
        fs::write(d.join("id_termaxal_ed25519"), "x").unwrap();
        assert_eq!(choose_new_key_name(d), "id_termaxal_ed25519_2");
        fs::write(d.join("id_termaxal_ed25519_2.pub"), "x").unwrap();
        assert_eq!(choose_new_key_name(d), "id_termaxal_ed25519_3");
    }

    #[test]
    fn validate_public_key_lines() {
        let t = tempfile::tempdir().unwrap();
        let line = make_key(t.path(), "k").authorized_keys_line;
        let (normalized, type_blob) = validate_openssh_public_key(&format!("  {line}  ")).unwrap();
        assert_eq!(normalized, line);
        assert!(type_blob.starts_with("ssh-ed25519 "));
        assert!(
            !type_blob.contains("k@test"),
            "comment is not part of type+blob"
        );

        for bad in [
            String::new(),
            "   ".to_string(),
            format!("{line}\n{line}"),
            format!("{line}\rextra"),
            format!("{line}\0"),
            "ssh-ed25519 notbase64!!".to_string(),
        ] {
            assert!(validate_openssh_public_key(&bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn resolve_existing_key_prefers_ed25519_and_matches_names() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path();
        assert!(resolve_existing_key(None, Some(d)).unwrap().is_none());

        make_key(d, "zzz_custom");
        let only = resolve_existing_key(None, Some(d)).unwrap().unwrap();
        assert_eq!(only.name, "zzz_custom");

        make_key(d, "id_rsa"); // name only; still an ed25519 key
        make_key(d, "id_ed25519");
        let best = resolve_existing_key(None, Some(d)).unwrap().unwrap();
        assert_eq!(best.name, "id_ed25519");

        for spec in ["zzz_custom", "zzz_custom.pub"] {
            let k = resolve_existing_key(Some(spec), Some(d)).unwrap().unwrap();
            assert_eq!(k.name, "zzz_custom", "{spec}");
        }
        let by_path = d.join("id_rsa").display().to_string();
        let k = resolve_existing_key(Some(&by_path), Some(d))
            .unwrap()
            .unwrap();
        assert_eq!(k.name, "id_rsa");
        // Blank names behave like "no key specified".
        let k = resolve_existing_key(Some("   "), Some(d)).unwrap().unwrap();
        assert_eq!(k.name, "id_ed25519");
    }

    #[test]
    fn resolve_existing_key_outside_dir_and_missing() {
        let keys = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        make_key(other.path(), "elsewhere");
        let explicit = other.path().join("elsewhere").display().to_string();
        let k = resolve_existing_key(Some(&explicit), Some(keys.path()))
            .unwrap()
            .unwrap();
        assert_eq!(k.name, "elsewhere");
        assert_eq!(k.path, explicit);
        assert_eq!(
            k.pub_path.as_deref(),
            Some(format!("{explicit}.pub").as_str())
        );
        assert!(k.fingerprint.starts_with("SHA256:"));

        let missing = other.path().join("nope").display().to_string();
        let err = resolve_existing_key(Some(&missing), Some(keys.path())).unwrap_err();
        assert!(matches!(err, Error::NotFound(_)), "{err}");
    }

    #[cfg(unix)]
    #[test]
    fn check_key_encryption_flags_loose_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let t = tempfile::tempdir().unwrap();
        make_key(t.path(), "loose");
        let p = t.path().join("loose");
        let (_, _, w) = check_key_encryption(&p);
        assert!(!w.iter().any(|w| w.contains("permissions")), "{w:?}");
        fs::set_permissions(&p, fs::Permissions::from_mode(0o644)).unwrap();
        let (_, unenc, w) = check_key_encryption(&p);
        assert!(unenc);
        assert!(w.iter().any(|w| w.contains("0644")), "{w:?}");
    }

    #[test]
    fn check_key_encryption_missing_or_non_key_files() {
        let t = tempfile::tempdir().unwrap();
        assert_eq!(
            check_key_encryption(&t.path().join("absent")),
            (false, false, Vec::new())
        );
        let junk = t.path().join("junk");
        fs::write(&junk, "hello").unwrap();
        let (enc, unenc, _) = check_key_encryption(&junk);
        assert!(!enc && !unenc);
    }
}
