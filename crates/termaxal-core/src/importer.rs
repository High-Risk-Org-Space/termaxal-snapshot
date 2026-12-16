// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Universal Importer for Termaxal.
//!
//! Imports SSH connection profiles, vaults, port forwarding presets,
//! and cryptographic keys from major desktop and mobile SSH clients:
//!
//! - **Desktop**:
//!   - OpenSSH `~/.ssh/config`
//!   - PuTTY / KiTTY (`.reg` registry export and `.session`/INI files)
//!   - MobaXterm (`.mxtsessions` / INI bookmarks)
//!   - Termius Desktop (JSON)
//!   - Tabby / Terminus (`config.yaml` / JSON)
//!   - CSV / TSV spreadsheets
//! - **Mobile (Popular Alternatives)**:
//!   - JuiceSSH (Android #1 - JSON backups with connections, identities, and port forwards)
//!   - Prompt by Panic (iOS #1 - JSON server exports)
//!   - Termius Mobile (iOS & Android - JSON export)
//!   - ConnectBot (Android - XML export and URI lists)
//!   - Termux (Android - `~/.ssh/config`)
//!
//! Also provides automated desktop discovery (`scan_desktop`) to detect
//! local `~/.ssh/config` entries and existing SSH keys with zero configuration.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::{Error, Result};
use crate::paths::ensure_private_dir;
use crate::target::home_dir;
use crate::vault::{VaultHost, VaultPreset, VaultPresetForward};

/// Detected or requested import format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ImportFormat {
    Auto,
    OpenSsh,
    Termius,
    JuiceSsh,
    Prompt,
    Putty,
    MobaXterm,
    ConnectBot,
    Csv,
    SshUri,
}

impl std::str::FromStr for ImportFormat {
    type Err = Error;

    fn from_str(s: &str) -> Result<Self> {
        match s.to_ascii_lowercase().trim() {
            "auto" => Ok(Self::Auto),
            "openssh" | "ssh" | "config" => Ok(Self::OpenSsh),
            "termius" => Ok(Self::Termius),
            "juicessh" | "juice" => Ok(Self::JuiceSsh),
            "prompt" | "panic" => Ok(Self::Prompt),
            "putty" | "kitty" | "reg" => Ok(Self::Putty),
            "mobaxterm" | "moba" | "mxtsessions" => Ok(Self::MobaXterm),
            "connectbot" | "bot" => Ok(Self::ConnectBot),
            "csv" | "tsv" => Ok(Self::Csv),
            "uri" | "ssh_uri" => Ok(Self::SshUri),
            _ => Err(Error::InvalidParams(format!(
                "unsupported import format: {s}"
            ))),
        }
    }
}

/// Metadata about an imported or discovered SSH key.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportedKeyInfo {
    pub name: String,
    pub path: Option<String>,
    pub algorithm: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub public_key: Option<String>,
    #[serde(default)]
    pub has_passphrase: bool,
}

/// Summary result of an import parsing operation.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ImportResult {
    pub format: String,
    pub source_description: String,
    pub hosts: Vec<VaultHost>,
    pub presets: Vec<VaultPreset>,
    pub keys: Vec<ImportedKeyInfo>,
    pub warnings: Vec<String>,
}

/// Desktop scan report listing discovered configurations and keys.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DesktopScanReport {
    pub ssh_config_path: Option<String>,
    pub hosts: Vec<VaultHost>,
    pub keys: Vec<ImportedKeyInfo>,
    pub putty_sessions_found: usize,
    pub notes: Vec<String>,
}

/// Detect import format from the text contents or filename.
pub fn detect_format(content: &str, file_hint: Option<&str>) -> ImportFormat {
    let lower_hint = file_hint
        .map(|h| h.to_ascii_lowercase())
        .unwrap_or_default();
    let trimmed = content.trim();

    // Check by file extension first if distinctive
    if lower_hint.ends_with(".mxtsessions") {
        return ImportFormat::MobaXterm;
    }
    if lower_hint.ends_with(".reg") {
        return ImportFormat::Putty;
    }

    // JSON checks
    if (trimmed.starts_with('{') || trimmed.starts_with('['))
        && let Ok(v) = serde_json::from_str::<Value>(trimmed)
    {
        // JuiceSSH has "connections" and ("identities" or "snippets" or "port_forwards")
        if v.get("connections").is_some()
            && (v.get("identities").is_some()
                || v.get("snippets").is_some()
                || v.get("port_forwards").is_some())
        {
            return ImportFormat::JuiceSsh;
        }

        // Prompt has "servers"
        if v.get("servers").is_some() {
            return ImportFormat::Prompt;
        }

        // Termius has "hosts" or is an array of hosts with label/address
        if v.get("hosts").is_some() {
            return ImportFormat::Termius;
        }
        if let Some(arr) = v.as_array()
            && let Some(first) = arr.first()
        {
            if first.get("address").is_some() && first.get("label").is_some() {
                return ImportFormat::Termius;
            }
            if first.get("address").is_some() && first.get("name").is_some() {
                return ImportFormat::Prompt;
            }
        }
    }

    // PuTTY Windows Registry (.reg) or KiTTY session
    if content.contains("[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions")
        || (content.contains("HostName=") && content.contains("PortNumber="))
    {
        return ImportFormat::Putty;
    }

    // MobaXterm bookmark lines (#109# is SSH)
    if content.contains("#109#") || content.contains("[Bookmarks") {
        return ImportFormat::MobaXterm;
    }

    // ConnectBot XML
    if content.contains("<ConnectBot")
        || (content.contains("<host") && content.contains("hostname="))
    {
        return ImportFormat::ConnectBot;
    }

    // CSV / TSV with headers
    let first_line = trimmed.lines().next().unwrap_or("").to_ascii_lowercase();
    if (first_line.contains("host") || first_line.contains("alias") || first_line.contains("name"))
        && (first_line.contains(',') || first_line.contains('\t'))
    {
        return ImportFormat::Csv;
    }

    // OpenSSH config checks (Host / HostName / IdentityFile)
    for line in trimmed.lines() {
        let l = line.trim();
        if l.starts_with("Host ") || l.starts_with("HostName ") || l.starts_with("IdentityFile ") {
            return ImportFormat::OpenSsh;
        }
    }

    // SSH URI checks (ssh://user@host:port)
    if trimmed.lines().any(|l| l.trim().starts_with("ssh://")) {
        return ImportFormat::SshUri;
    }

    // Fallback: check if OpenSSH keywords exist anywhere
    if content.contains("Host ") {
        ImportFormat::OpenSsh
    } else {
        ImportFormat::Csv
    }
}

/// Parse content according to specified or auto-detected format.
pub fn parse_import(
    content: &str,
    format: ImportFormat,
    source_name: Option<&str>,
) -> Result<ImportResult> {
    let resolved_format = match format {
        ImportFormat::Auto => detect_format(content, source_name),
        f => f,
    };

    let desc = source_name.unwrap_or("Input data").to_string();

    match resolved_format {
        ImportFormat::Auto => Err(Error::InvalidParams("failed to detect format".into())),
        ImportFormat::OpenSsh => parse_openssh(content, &desc),
        ImportFormat::Termius => parse_termius(content, &desc),
        ImportFormat::JuiceSsh => parse_juicessh(content, &desc),
        ImportFormat::Prompt => parse_prompt(content, &desc),
        ImportFormat::Putty => parse_putty(content, &desc),
        ImportFormat::MobaXterm => parse_mobaxterm(content, &desc),
        ImportFormat::ConnectBot => parse_connectbot(content, &desc),
        ImportFormat::Csv => parse_csv(content, &desc),
        ImportFormat::SshUri => parse_ssh_uris(content, &desc),
    }
}

// ---------------------------------------------------------------------------
// 1. OpenSSH Parser (`~/.ssh/config`)
// ---------------------------------------------------------------------------

fn expand_include_files_importer(pattern: &str) -> Vec<PathBuf> {
    let home = home_dir().unwrap_or_else(|| PathBuf::from("."));
    let ssh_dir = home.join(".ssh");

    let resolved = if pattern.starts_with("~/") || pattern == "~" {
        home.join(&pattern[2..])
    } else if Path::new(pattern).is_relative() {
        ssh_dir.join(pattern)
    } else {
        PathBuf::from(pattern)
    };

    if resolved.is_file() {
        return vec![resolved];
    }

    if let Some(parent) = resolved.parent() {
        let file_pattern = resolved.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if file_pattern.contains('*') && parent.is_dir() {
            let mut results = Vec::new();
            if let Ok(entries) = fs::read_dir(parent) {
                for entry in entries.flatten() {
                    let p = entry.path();
                    if p.is_file() {
                        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
                        let matches = if file_pattern == "*" {
                            !name.starts_with('.')
                        } else if let Some(suffix) = file_pattern.strip_prefix('*') {
                            name.ends_with(suffix)
                        } else {
                            false
                        };
                        if matches {
                            results.push(p);
                        }
                    }
                }
            }
            results.sort();
            return results;
        }
    }

    Vec::new()
}

fn strip_inline_comment(s: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    let mut prev_ws = true;
    for (idx, ch) in s.char_indices() {
        match ch {
            '\'' if !in_double => {
                in_single = !in_single;
                prev_ws = false;
            }
            '"' if !in_single => {
                in_double = !in_double;
                prev_ws = false;
            }
            '#' if !in_single && !in_double && prev_ws => {
                return s[..idx].trim_end();
            }
            _ => {
                prev_ws = ch.is_whitespace();
            }
        }
    }
    s.trim_end()
}

pub fn parse_openssh(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let mut warnings = Vec::new();

    let mut current_aliases: Vec<String> = Vec::new();
    let mut cur_hostname: Option<String> = None;
    let mut cur_port: u16 = 22;
    let mut cur_user: Option<String> = None;
    let mut cur_identity: Option<String> = None;
    let mut cur_tags: Vec<String> = vec!["imported:openssh".into()];

    let flush = |aliases: &Vec<String>,
                 hostname: &Option<String>,
                 port: u16,
                 user: &Option<String>,
                 identity: &Option<String>,
                 tags: &Vec<String>,
                 hosts: &mut Vec<VaultHost>| {
        for alias in aliases {
            if alias == "*" || alias.contains('*') || alias.contains('?') {
                continue;
            }
            let host_addr = hostname.clone().unwrap_or_else(|| alias.clone());
            hosts.push(VaultHost {
                alias: alias.clone(),
                hostname: host_addr,
                port,
                user: user.clone(),
                identity_file: identity.clone(),
                tags: tags.clone(),
            });
        }
    };

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }

        // Comment line with possible tags `# Tag: cloud, prod`
        if line.starts_with('#') {
            let comment = line.trim_start_matches('#').trim();
            if let Some(rest) = comment
                .strip_prefix("tags:")
                .or_else(|| comment.strip_prefix("Tags:"))
            {
                for t in rest.split(',') {
                    let cleaned = t.trim().to_string();
                    if !cleaned.is_empty() && !cur_tags.contains(&cleaned) {
                        cur_tags.push(cleaned);
                    }
                }
            }
            continue;
        }

        let (keyword, rest) = if let Some(idx) = line.find(|c: char| c.is_whitespace() || c == '=')
        {
            let k = &line[..idx];
            let r = strip_inline_comment(
                line[idx + 1..].trim_start_matches(|c: char| c.is_whitespace() || c == '='),
            );
            (k, r)
        } else {
            continue;
        };

        if keyword.eq_ignore_ascii_case("Host") {
            // Flush previous section
            if !current_aliases.is_empty() {
                flush(
                    &current_aliases,
                    &cur_hostname,
                    cur_port,
                    &cur_user,
                    &cur_identity,
                    &cur_tags,
                    &mut hosts,
                );
            }

            current_aliases = rest
                .split_whitespace()
                .map(|s| s.trim().trim_matches('"').trim_matches('\'').to_string())
                .filter(|s| !s.is_empty())
                .collect();
            cur_hostname = None;
            cur_port = 22;
            cur_user = None;
            cur_identity = None;
            cur_tags = vec!["imported:openssh".into()];
        } else if keyword.eq_ignore_ascii_case("HostName") {
            cur_hostname = Some(rest.trim().trim_matches('"').trim_matches('\'').to_string());
        } else if keyword.eq_ignore_ascii_case("Port") {
            let port_str = rest.trim().trim_matches('"').trim_matches('\'');
            if let Ok(p) = port_str.parse::<u16>() {
                cur_port = p;
            } else {
                warnings.push(format!(
                    "invalid port '{port_str}' for host {:?}",
                    current_aliases
                ));
            }
        } else if keyword.eq_ignore_ascii_case("User") {
            cur_user = Some(rest.trim().trim_matches('"').trim_matches('\'').to_string());
        } else if keyword.eq_ignore_ascii_case("IdentityFile") {
            cur_identity = Some(rest.trim().trim_matches('"').trim_matches('\'').to_string());
        } else if keyword.eq_ignore_ascii_case("Include") {
            let inc_pattern = rest.trim().trim_matches('"').trim_matches('\'');
            let inc_files = expand_include_files_importer(inc_pattern);
            for file in inc_files {
                if let Ok(inc_content) = fs::read_to_string(&file)
                    && let Ok(res) = parse_openssh(&inc_content, &file.display().to_string())
                {
                    hosts.extend(res.hosts);
                    warnings.extend(res.warnings);
                }
            }
        }
    }

    if !current_aliases.is_empty() {
        flush(
            &current_aliases,
            &cur_hostname,
            cur_port,
            &cur_user,
            &cur_identity,
            &cur_tags,
            &mut hosts,
        );
    }

    Ok(ImportResult {
        format: "openssh".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 2. Termius Parser (Desktop macOS/Win/Linux & Mobile iOS/Android)
// ---------------------------------------------------------------------------

pub fn parse_termius(content: &str, source: &str) -> Result<ImportResult> {
    let root: Value = serde_json::from_str(content)
        .map_err(|e| Error::InvalidParams(format!("invalid Termius JSON: {e}")))?;

    let mut hosts = Vec::new();
    let warnings = Vec::new();

    let items: Vec<&Value> = if let Some(arr) = root.as_array() {
        arr.iter().collect()
    } else if let Some(arr) = root.get("hosts").and_then(|v| v.as_array()) {
        arr.iter().collect()
    } else if let Some(arr) = root.get("items").and_then(|v| v.as_array()) {
        arr.iter().collect()
    } else {
        return Err(Error::InvalidParams(
            "no host list found in Termius JSON".into(),
        ));
    };

    for item in items {
        let address = item
            .get("address")
            .or_else(|| item.get("hostname"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();

        if address.is_empty() {
            continue;
        }

        let label = item
            .get("label")
            .or_else(|| item.get("name"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(address);

        let port = item
            .get("port")
            .and_then(|v| v.as_u64())
            .map(|p| p as u16)
            .unwrap_or(22);

        let user = item
            .get("username")
            .or_else(|| item.get("user"))
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());

        let mut tags = vec!["imported:termius".to_string()];
        if let Some(tag_arr) = item.get("tags").and_then(|v| v.as_array()) {
            for t in tag_arr {
                if let Some(s) = t.as_str() {
                    tags.push(s.to_string());
                }
            }
        }
        if let Some(group) = item.get("group").and_then(|v| v.as_str()) {
            tags.push(group.to_string());
        }

        hosts.push(VaultHost {
            alias: label.to_string(),
            hostname: address.to_string(),
            port,
            user,
            identity_file: None,
            tags,
        });
    }

    Ok(ImportResult {
        format: "termius".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 3. JuiceSSH Parser (Android #1 SSH Client)
// ---------------------------------------------------------------------------

pub fn parse_juicessh(content: &str, source: &str) -> Result<ImportResult> {
    let root: Value = serde_json::from_str(content)
        .map_err(|e| Error::InvalidParams(format!("invalid JuiceSSH JSON: {e}")))?;

    let mut hosts = Vec::new();
    let mut presets = Vec::new();
    let warnings = Vec::new();

    // Index identities by id -> username
    let mut identity_map: HashMap<String, String> = HashMap::new();
    if let Some(id_arr) = root.get("identities").and_then(|v| v.as_array()) {
        for ident in id_arr {
            if let (Some(id), Some(user)) = (
                ident.get("id").and_then(|v| v.as_str()),
                ident.get("username").and_then(|v| v.as_str()),
            ) {
                identity_map.insert(id.to_string(), user.to_string());
            }
        }
    }

    // Index connections by id -> alias/address
    let mut conn_map: HashMap<String, String> = HashMap::new();

    if let Some(conn_arr) = root.get("connections").and_then(|v| v.as_array()) {
        for conn in conn_arr {
            let addr = conn
                .get("address")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if addr.is_empty() {
                continue;
            }

            let nickname = conn
                .get("nickname")
                .and_then(|v| v.as_str())
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(addr);

            let id = conn.get("id").and_then(|v| v.as_str()).unwrap_or("");
            if !id.is_empty() {
                conn_map.insert(id.to_string(), nickname.to_string());
            }

            let port = conn
                .get("port")
                .and_then(|v| v.as_u64())
                .map(|p| p as u16)
                .unwrap_or(22);

            let user = conn
                .get("identity")
                .and_then(|v| v.as_str())
                .and_then(|id| identity_map.get(id))
                .cloned()
                .or_else(|| {
                    conn.get("username")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string())
                });

            let mut tags = vec![
                "imported:juicessh".to_string(),
                "mobile:android".to_string(),
            ];
            if let Some(group) = conn.get("group").and_then(|v| v.as_str()) {
                tags.push(group.to_string());
            }

            hosts.push(VaultHost {
                alias: nickname.to_string(),
                hostname: addr.to_string(),
                port,
                user,
                identity_file: None,
                tags,
            });
        }
    }

    // Parse port_forwards into Termaxal Presets
    if let Some(pf_arr) = root.get("port_forwards").and_then(|v| v.as_array()) {
        for pf in pf_arr {
            let name = pf
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("juicessh-tunnel");
            let conn_id = pf.get("connection").and_then(|v| v.as_str()).unwrap_or("");
            let target = conn_map
                .get(conn_id)
                .cloned()
                .unwrap_or_else(|| "default".into());

            let lport = pf.get("port").and_then(|v| v.as_u64()).map(|p| p as u16);
            let rport = pf
                .get("remote_port")
                .and_then(|v| v.as_u64())
                .map(|p| p as u16)
                .unwrap_or(80);
            let rhost = pf
                .get("host")
                .and_then(|v| v.as_str())
                .unwrap_or("localhost")
                .to_string();

            presets.push(VaultPreset {
                name: name.to_string(),
                target,
                forwards: vec![VaultPresetForward::local(lport, rhost, rport)],
            });
        }
    }

    Ok(ImportResult {
        format: "juicessh".into(),
        source_description: source.to_string(),
        hosts,
        presets,
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 4. Panic Prompt Parser (iOS #1 SSH Client)
// ---------------------------------------------------------------------------

pub fn parse_prompt(content: &str, source: &str) -> Result<ImportResult> {
    let root: Value = serde_json::from_str(content)
        .map_err(|e| Error::InvalidParams(format!("invalid Prompt JSON: {e}")))?;

    let mut hosts = Vec::new();
    let warnings = Vec::new();

    let items: Vec<&Value> = if let Some(arr) = root.as_array() {
        arr.iter().collect()
    } else if let Some(arr) = root.get("servers").and_then(|v| v.as_array()) {
        arr.iter().collect()
    } else {
        return Err(Error::InvalidParams(
            "no servers found in Prompt JSON".into(),
        ));
    };

    for item in items {
        let addr = item
            .get("address")
            .or_else(|| item.get("host"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        if addr.is_empty() {
            continue;
        }

        let name = item
            .get("name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(addr);

        let port = item
            .get("port")
            .and_then(|v| v.as_u64())
            .map(|p| p as u16)
            .unwrap_or(22);

        let user = item
            .get("username")
            .or_else(|| item.get("user"))
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());

        let mut tags = vec!["imported:prompt".to_string(), "mobile:ios".to_string()];
        if let Some(key_name) = item.get("keyName").and_then(|v| v.as_str()) {
            tags.push(format!("key:{}", key_name));
        }

        hosts.push(VaultHost {
            alias: name.to_string(),
            hostname: addr.to_string(),
            port,
            user,
            identity_file: None,
            tags,
        });
    }

    Ok(ImportResult {
        format: "prompt".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 5. PuTTY / KiTTY Parser (Desktop Windows & Linux)
// ---------------------------------------------------------------------------

pub fn parse_putty(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let warnings = Vec::new();

    // Check if this is a Windows Registry file (.reg)
    let is_reg = content.contains("[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions");

    if is_reg {
        let mut cur_session: Option<String> = None;
        let mut cur_host: Option<String> = None;
        let mut cur_port: u16 = 22;
        let mut cur_user: Option<String> = None;
        let mut cur_key: Option<String> = None;

        let flush = |session: &Option<String>,
                     host: &Option<String>,
                     port: u16,
                     user: &Option<String>,
                     key: &Option<String>,
                     hosts: &mut Vec<VaultHost>| {
            if let Some(sess) = session {
                if sess.eq_ignore_ascii_case("Default%20Settings") {
                    return;
                }
                let decoded_name = percent_decode(sess);
                if let Some(h) = host {
                    hosts.push(VaultHost {
                        alias: decoded_name,
                        hostname: h.clone(),
                        port,
                        user: user.clone(),
                        identity_file: key.clone(),
                        tags: vec!["imported:putty".into()],
                    });
                }
            }
        };

        for raw_line in content.lines() {
            let line = raw_line.trim();
            if line.starts_with("[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\") {
                flush(
                    &cur_session,
                    &cur_host,
                    cur_port,
                    &cur_user,
                    &cur_key,
                    &mut hosts,
                );
                let sess = line
                    .strip_prefix("[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\")
                    .and_then(|s| s.strip_suffix(']'))
                    .unwrap_or("");
                cur_session = Some(sess.to_string());
                cur_host = None;
                cur_port = 22;
                cur_user = None;
                cur_key = None;
            } else if let Some((k, v)) = line.split_once('=') {
                let key = k.trim().trim_matches('"');
                let val = v.trim().trim_matches('"');
                if key.eq_ignore_ascii_case("HostName") {
                    if !val.is_empty() {
                        cur_host = Some(val.to_string());
                    }
                } else if key.eq_ignore_ascii_case("PortNumber") {
                    if let Some(hex) = val.strip_prefix("dword:") {
                        if let Ok(p) = u16::from_str_radix(hex, 16) {
                            cur_port = p;
                        }
                    } else if let Ok(p) = val.parse::<u16>() {
                        cur_port = p;
                    }
                } else if key.eq_ignore_ascii_case("UserName") {
                    if !val.is_empty() {
                        cur_user = Some(val.to_string());
                    }
                } else if key.eq_ignore_ascii_case("PublicKeyFile") && !val.is_empty() {
                    cur_key = Some(val.replace("\\\\", "\\"));
                }
            }
        }
        flush(
            &cur_session,
            &cur_host,
            cur_port,
            &cur_user,
            &cur_key,
            &mut hosts,
        );
    } else {
        // Single session INI / KiTTY format
        let mut cur_host: Option<String> = None;
        let mut cur_port: u16 = 22;
        let mut cur_user: Option<String> = None;
        let mut cur_key: Option<String> = None;

        for line in content.lines() {
            if let Some((k, v)) = line.split_once('=') {
                let key = k.trim();
                let val = v.trim();
                if key.eq_ignore_ascii_case("HostName") {
                    cur_host = Some(val.to_string());
                } else if key.eq_ignore_ascii_case("PortNumber") {
                    if let Ok(p) = val.parse::<u16>() {
                        cur_port = p;
                    }
                } else if key.eq_ignore_ascii_case("UserName") {
                    cur_user = Some(val.to_string());
                } else if key.eq_ignore_ascii_case("PublicKeyFile") {
                    cur_key = Some(val.to_string());
                }
            }
        }

        if let Some(h) = cur_host {
            let alias = Path::new(source)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&h)
                .to_string();
            hosts.push(VaultHost {
                alias,
                hostname: h,
                port: cur_port,
                user: cur_user,
                identity_file: cur_key,
                tags: vec!["imported:putty".into()],
            });
        }
    }

    Ok(ImportResult {
        format: "putty".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 6. MobaXterm Parser (Desktop Windows)
// ---------------------------------------------------------------------------

pub fn parse_mobaxterm(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let warnings = Vec::new();

    // MobaXterm entries: Alias=#109#0#hostname#port#username#...
    // 109 is the internal code for SSH sessions
    for raw_line in content.lines() {
        let line = raw_line.trim();
        if let Some((alias, spec)) = line.split_once('=') {
            let alias = alias.trim();
            let spec = spec.trim();
            if spec.starts_with("#109#") {
                let parts: Vec<&str> = spec.split('#').collect();
                // parts[0] is empty, parts[1] is 109, parts[2] is sub-type,
                // parts[3] is host, parts[4] is port, parts[5] is username
                if parts.len() >= 6 {
                    let host = parts[3].trim();
                    let port = parts[4].parse::<u16>().unwrap_or(22);
                    let user = if parts[5].trim().is_empty() {
                        None
                    } else {
                        Some(parts[5].trim().to_string())
                    };

                    if !host.is_empty() {
                        hosts.push(VaultHost {
                            alias: alias.to_string(),
                            hostname: host.to_string(),
                            port,
                            user,
                            identity_file: None,
                            tags: vec!["imported:mobaxterm".into()],
                        });
                    }
                }
            }
        }
    }

    Ok(ImportResult {
        format: "mobaxterm".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 7. ConnectBot Parser (Android Classic)
// ---------------------------------------------------------------------------

pub fn parse_connectbot(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let warnings = Vec::new();

    // XML tag parsing: <host nickname="..." username="..." hostname="..." port="..." />
    for line in content.lines() {
        let l = line.trim();
        if l.starts_with("<host ") || l.contains("<host ") {
            let extract_attr = |attr: &str| -> Option<String> {
                let pat = format!("{attr}=\"");
                if let Some(pos) = l.find(&pat) {
                    let rest = &l[pos + pat.len()..];
                    if let Some(end) = rest.find('"') {
                        return Some(rest[..end].to_string());
                    }
                }
                None
            };

            let nickname = extract_attr("nickname");
            let hostname = extract_attr("hostname");
            let username = extract_attr("username");
            let port = extract_attr("port")
                .and_then(|p| p.parse::<u16>().ok())
                .unwrap_or(22);

            if let Some(h) = hostname
                && !h.is_empty()
            {
                let alias = nickname.unwrap_or_else(|| h.clone());
                hosts.push(VaultHost {
                    alias,
                    hostname: h,
                    port,
                    user: username,
                    identity_file: None,
                    tags: vec!["imported:connectbot".into(), "mobile:android".into()],
                });
            }
        }
    }

    Ok(ImportResult {
        format: "connectbot".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 8. CSV / TSV Parser
// ---------------------------------------------------------------------------

pub fn parse_csv(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let mut warnings = Vec::new();

    let lines: Vec<&str> = content.lines().filter(|l| !l.trim().is_empty()).collect();
    if lines.is_empty() {
        return Ok(ImportResult::default());
    }

    let first_line = lines[0];
    let delimiter = if first_line.contains('\t') { '\t' } else { ',' };

    let headers: Vec<String> = first_line
        .split(delimiter)
        .map(|s| s.trim().trim_matches('"').to_ascii_lowercase())
        .collect();

    let find_col = |candidates: &[&str]| -> Option<usize> {
        for (i, h) in headers.iter().enumerate() {
            for c in candidates {
                if h == *c || h.contains(*c) {
                    return Some(i);
                }
            }
        }
        None
    };

    let alias_idx = find_col(&["alias", "name", "nickname", "label", "title"]);
    let host_idx = find_col(&["hostname", "host", "address", "ip", "server"]);
    let port_idx = find_col(&["port"]);
    let user_idx = find_col(&["user", "username", "login"]);
    let key_idx = find_col(&["key", "identity", "identity_file", "key_path"]);
    let tags_idx = find_col(&["tag", "tags", "group", "category"]);

    if host_idx.is_none() && alias_idx.is_none() {
        return Err(Error::InvalidParams(
            "no host or alias column recognized in CSV".into(),
        ));
    }

    for (row_num, line) in lines.iter().enumerate().skip(1) {
        let cols: Vec<&str> = line
            .split(delimiter)
            .map(|s| s.trim().trim_matches('"'))
            .collect();

        let host = host_idx
            .and_then(|i| cols.get(i).copied())
            .filter(|s| !s.is_empty());
        let alias = alias_idx
            .and_then(|i| cols.get(i).copied())
            .filter(|s| !s.is_empty())
            .or(host);

        if let (Some(a), Some(h)) = (alias, host) {
            let port = port_idx
                .and_then(|i| cols.get(i).and_then(|s| s.parse::<u16>().ok()))
                .unwrap_or(22);
            let user = user_idx
                .and_then(|i| cols.get(i).copied())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());
            let key = key_idx
                .and_then(|i| cols.get(i).copied())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());

            let mut tags = vec!["imported:csv".to_string()];
            if let Some(t_str) = tags_idx.and_then(|i| cols.get(i).copied()) {
                for t in t_str.split(';') {
                    let cleaned = t.trim().to_string();
                    if !cleaned.is_empty() {
                        tags.push(cleaned);
                    }
                }
            }

            hosts.push(VaultHost {
                alias: a.to_string(),
                hostname: h.to_string(),
                port,
                user,
                identity_file: key,
                tags,
            });
        } else {
            warnings.push(format!(
                "skipped row {} due to missing host or alias",
                row_num + 1
            ));
        }
    }

    Ok(ImportResult {
        format: "csv".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 9. SSH URIs Parser (`ssh://user@host:port#alias`)
// ---------------------------------------------------------------------------

pub fn parse_ssh_uris(content: &str, source: &str) -> Result<ImportResult> {
    let mut hosts = Vec::new();
    let warnings = Vec::new();

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        let (uri_part, alias_part) = match line.split_once('#') {
            Some((u, a)) => (u.trim(), Some(percent_decode(a.trim()))),
            None => (line, None),
        };

        let (uri_base, query_part) = match uri_part.split_once('?') {
            Some((b, q)) => (b.trim(), Some(q.trim())),
            None => (uri_part, None),
        };

        let mut identity_file: Option<String> = None;
        let mut tags = vec!["imported:uri".to_string()];
        if let Some(q) = query_part {
            for pair in q.split('&') {
                if let Some((k, v)) = pair.split_once('=') {
                    let val = percent_decode(v.trim());
                    if val.is_empty() {
                        continue;
                    }
                    match k.trim() {
                        "identity" | "key" | "identity_file" => identity_file = Some(val),
                        "tag" | "tags" => {
                            for t in val.split(',') {
                                let t = t.trim();
                                if !t.is_empty() && !tags.iter().any(|x| x == t) {
                                    tags.push(t.to_string());
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
        }

        let stripped = uri_base.strip_prefix("ssh://").unwrap_or(uri_base);

        let (user, host_port) = match stripped.split_once('@') {
            Some((u, hp)) => (Some(u.to_string()), hp),
            None => (None, stripped),
        };

        let host_port = host_port.trim_end_matches('/');
        let port_or_default = |p: &str| p.parse::<u16>().unwrap_or(22);
        let (host, port) = if let Some(rest) = host_port.strip_prefix('[')
            && let Some((h, after)) = rest.split_once(']')
        {
            // Bracketed IPv6 literal: `[v6]` or `[v6]:port`.
            (
                h.to_string(),
                after.strip_prefix(':').map_or(22, port_or_default),
            )
        } else if host_port.matches(':').count() == 1 {
            let (h, p) = host_port.split_once(':').expect("one colon");
            (h.to_string(), port_or_default(p))
        } else {
            // Bare hostname, or unbracketed IPv6 literal (no port).
            (host_port.to_string(), 22)
        };

        if !host.is_empty() {
            let alias = alias_part.unwrap_or_else(|| host.clone());
            hosts.push(VaultHost {
                alias,
                hostname: host,
                port,
                user,
                identity_file,
                tags,
            });
        }
    }

    Ok(ImportResult {
        format: "ssh_uri".into(),
        source_description: source.to_string(),
        hosts,
        presets: Vec::new(),
        keys: Vec::new(),
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 10. Desktop Auto-Discovery (`scan_desktop`)
// ---------------------------------------------------------------------------

/// Scan standard desktop directories (`~/.ssh/config`, `~/.ssh/`, and PuTTY sessions)
/// to discover existing hosts and cryptographic keys ready for import.
pub fn scan_desktop() -> DesktopScanReport {
    let mut report = DesktopScanReport::default();

    if let Some(home) = home_dir() {
        let ssh_dir = home.join(".ssh");

        // 1. Scan ~/.ssh/config and ~/.ssh/config.d/
        let config_path = ssh_dir.join("config");
        if config_path.is_file() {
            report.ssh_config_path = Some(config_path.display().to_string());
            if let Ok(content) = fs::read_to_string(&config_path)
                && let Ok(res) = parse_openssh(&content, &config_path.display().to_string())
            {
                report.hosts.extend(res.hosts);
            }
        }

        // Also scan ~/.ssh/config.d/ and ~/.ssh/conf.d/
        for sub_dir_name in &["config.d", "conf.d"] {
            let sub_d = ssh_dir.join(sub_dir_name);
            if sub_d.is_dir()
                && let Ok(entries) = fs::read_dir(&sub_d)
            {
                for entry in entries.flatten() {
                    let p = entry.path();
                    if p.is_file()
                        && let Ok(content) = fs::read_to_string(&p)
                        && let Ok(res) = parse_openssh(&content, &p.display().to_string())
                    {
                        for h in res.hosts {
                            if !report
                                .hosts
                                .iter()
                                .any(|existing| existing.alias == h.alias)
                            {
                                report.hosts.push(h);
                            }
                        }
                    }
                }
            }
        }

        // Also scan the system-wide ssh_config if present (/etc/ssh on Unix;
        // %PROGRAMDATA%\ssh for the Windows built-in OpenSSH).
        #[cfg(windows)]
        let etc_config = std::env::var_os("PROGRAMDATA")
            .map(|d| PathBuf::from(d).join("ssh").join("ssh_config"))
            .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData\ssh\ssh_config"));
        #[cfg(not(windows))]
        let etc_config = PathBuf::from("/etc/ssh/ssh_config");
        if etc_config.is_file()
            && let Ok(content) = fs::read_to_string(&etc_config)
            && let Ok(res) = parse_openssh(&content, &etc_config.to_string_lossy())
        {
            for h in res.hosts {
                if !report
                    .hosts
                    .iter()
                    .any(|existing| existing.alias == h.alias)
                {
                    report.hosts.push(h);
                }
            }
        }

        // 2. Scan ~/.ssh/ for keys
        if ssh_dir.is_dir()
            && let Ok(entries) = fs::read_dir(&ssh_dir)
        {
            for entry in entries.flatten() {
                let path = entry.path();
                let name = entry.file_name().to_string_lossy().to_string();

                // Only inspect private key candidates (not .pub, known_hosts, config, etc.)
                if name.ends_with(".pub")
                    || name == "config"
                    || name.starts_with("known_hosts")
                    || name.starts_with("authorized_keys")
                {
                    continue;
                }

                if path.is_file() {
                    let pub_path = path.with_extension("pub");
                    let pub_key = if pub_path.is_file() {
                        fs::read_to_string(&pub_path)
                            .ok()
                            .map(|s| s.trim().to_string())
                    } else {
                        None
                    };

                    let algo = if name.contains("ed25519") {
                        "ed25519"
                    } else if name.contains("rsa") {
                        "rsa"
                    } else if name.contains("ecdsa") {
                        "ecdsa"
                    } else {
                        "ssh-key"
                    };

                    let (has_passphrase, _, _) = crate::keymgr::check_key_encryption(&path);

                    report.keys.push(ImportedKeyInfo {
                        name,
                        path: Some(path.display().to_string()),
                        algorithm: algo.to_string(),
                        public_key: pub_key,
                        has_passphrase,
                    });
                }
            }
        }

        // 3. Scan ~/.putty/sessions (Linux/macOS PuTTY)
        let putty_dir = home.join(".putty").join("sessions");
        if putty_dir.is_dir()
            && let Ok(entries) = fs::read_dir(&putty_dir)
        {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_file() {
                    report.putty_sessions_found += 1;
                    if let Ok(content) = fs::read_to_string(&path)
                        && let Ok(res) = parse_putty(&content, &path.display().to_string())
                    {
                        report.hosts.extend(res.hosts);
                    }
                }
            }
        }
    }

    report.notes.push(format!(
        "Discovered {} hosts and {} keys from desktop environment.",
        report.hosts.len(),
        report.keys.len()
    ));

    report
}

/// Helper function to write an imported private/public key into `~/.ssh/` with secure 0600 permissions.
pub fn save_imported_key(
    name: &str,
    private_key_pem: &str,
    public_key_line: Option<&str>,
) -> Result<PathBuf> {
    let ssh_dir = home_dir()
        .map(|h| h.join(".ssh"))
        .ok_or_else(|| Error::NotFound("unable to determine home directory".into()))?;

    ensure_private_dir(&ssh_dir)?;

    let priv_path = ssh_dir.join(name);
    fs::write(&priv_path, private_key_pem).map_err(Error::Io)?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let perms = fs::Permissions::from_mode(0o600);
        let _ = fs::set_permissions(&priv_path, perms);
    }

    if let Some(pub_str) = public_key_line {
        let pub_path = ssh_dir.join(format!("{name}.pub"));
        fs::write(&pub_path, pub_str).map_err(Error::Io)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let perms = fs::Permissions::from_mode(0o644);
            let _ = fs::set_permissions(&pub_path, perms);
        }
    }

    Ok(priv_path)
}

/// Append imported hosts to the user's `~/.ssh/config` file.
pub fn append_to_ssh_config(hosts: &[VaultHost]) -> Result<()> {
    if hosts.is_empty() {
        return Ok(());
    }
    let home =
        home_dir().ok_or_else(|| Error::NotFound("cannot determine home directory".into()))?;
    let ssh_dir = home.join(".ssh");
    ensure_private_dir(&ssh_dir)?;
    let config_path = ssh_dir.join("config");

    let mut out = String::new();
    out.push_str("\n# Imported by Termaxal\n");
    for h in hosts {
        out.push_str(&format!("Host {}\n", h.alias));
        out.push_str(&format!("    HostName {}\n", h.hostname));
        if h.port != 22 {
            out.push_str(&format!("    Port {}\n", h.port));
        }
        if let Some(u) = &h.user {
            out.push_str(&format!("    User {}\n", u));
        }
        if let Some(id) = &h.identity_file {
            out.push_str(&format!("    IdentityFile {}\n", id));
        }
    }

    use std::io::Write;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&config_path)
        .map_err(Error::Io)?;
    file.write_all(out.as_bytes()).map_err(Error::Io)?;
    Ok(())
}

/// Decode URL-encoded string (e.g. `My%20Server` -> `My Server`).
///
/// Escapes are decoded to bytes and the result interpreted as UTF-8 (so
/// `caf%C3%A9` -> `café`), falling back to Latin-1 when the bytes are not
/// valid UTF-8 (`Caf%E9` -> `Café`). Malformed escapes
/// (`%`, `%2`, `%zz`) are kept verbatim.
fn percent_decode(s: &str) -> String {
    /// Decoded escape at `b[i..]` (`%` + two hex digits), if any.
    fn escape_at(b: &[u8], i: usize) -> Option<u8> {
        if b[i] == b'%'
            && i + 2 < b.len()
            && b[i + 1].is_ascii_hexdigit()
            && b[i + 2].is_ascii_hexdigit()
        {
            let hex = std::str::from_utf8(&b[i + 1..i + 3]).ok()?;
            u8::from_str_radix(hex, 16).ok()
        } else {
            None
        }
    }

    let src = s.as_bytes();
    let mut out = Vec::with_capacity(src.len());
    let mut i = 0;
    while i < src.len() {
        if let Some(byte) = escape_at(src, i) {
            out.push(byte);
            i += 3;
        } else {
            out.push(src[i]);
            i += 1;
        }
    }
    if let Ok(decoded) = String::from_utf8(out) {
        return decoded;
    }

    // Escapes are not UTF-8 (e.g. PuTTY session names in a Windows-1252 code
    // page): keep literal characters and map each escaped byte to the Latin-1
    // code point of the same value.
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < src.len() {
        if let Some(byte) = escape_at(src, i) {
            out.push(char::from(byte));
            i += 3;
        } else {
            let ch = s[i..].chars().next().expect("char boundary");
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_openssh() {
        let config = r#"
# Global note
Host web-prod
    HostName 198.51.100.2
    User ubuntu
    Port 2222
    IdentityFile ~/.ssh/id_prod
# Tags: aws, production

Host db-replica
    HostName 10.0.0.5
    User postgres
"#;
        let res = parse_openssh(config, "test_config").unwrap();
        assert_eq!(res.hosts.len(), 2);

        assert_eq!(res.hosts[0].alias, "web-prod");
        assert_eq!(res.hosts[0].hostname, "198.51.100.2");
        assert_eq!(res.hosts[0].port, 2222);
        assert_eq!(res.hosts[0].user.as_deref(), Some("ubuntu"));
        assert!(res.hosts[0].tags.contains(&"imported:openssh".to_string()));

        assert_eq!(res.hosts[1].alias, "db-replica");
        assert_eq!(res.hosts[1].hostname, "10.0.0.5");
        assert_eq!(res.hosts[1].port, 22);
        assert_eq!(res.hosts[1].user.as_deref(), Some("postgres"));
    }

    #[test]
    fn test_parse_openssh_tabs_and_equals() {
        let config =
            "Host\tcustom-alias\n\tHostName=192.168.1.100\n\tUser \"sysadmin\"\n\tPort 2202\n";
        let res = parse_openssh(config, "test_tabs").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "custom-alias");
        assert_eq!(res.hosts[0].hostname, "192.168.1.100");
        assert_eq!(res.hosts[0].user.as_deref(), Some("sysadmin"));
        assert_eq!(res.hosts[0].port, 2202);
    }

    #[test]
    fn test_parse_termius() {
        let termius_json = r#"{
            "hosts": [
                {
                    "label": "Termius Cloud",
                    "address": "cloud.example.com",
                    "port": 2200,
                    "username": "admin",
                    "tags": ["cloud"]
                }
            ]
        }"#;
        let res = parse_termius(termius_json, "termius.json").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "Termius Cloud");
        assert_eq!(res.hosts[0].hostname, "cloud.example.com");
        assert_eq!(res.hosts[0].port, 2200);
        assert_eq!(res.hosts[0].user.as_deref(), Some("admin"));
        assert!(res.hosts[0].tags.contains(&"cloud".to_string()));
    }

    #[test]
    fn test_parse_juicessh() {
        let juice_json = r#"{
            "identities": [
                { "id": "id-1", "nickname": "RootUser", "username": "root" }
            ],
            "connections": [
                {
                    "id": "c-1",
                    "nickname": "Android VPS",
                    "address": "192.168.1.50",
                    "port": 22,
                    "identity": "id-1"
                }
            ],
            "port_forwards": [
                {
                    "name": "DB Tunnel",
                    "connection": "c-1",
                    "port": 5432,
                    "host": "localhost",
                    "remote_port": 5432
                }
            ]
        }"#;
        let res = parse_juicessh(juice_json, "juicessh.json").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "Android VPS");
        assert_eq!(res.hosts[0].user.as_deref(), Some("root"));
        assert_eq!(res.presets.len(), 1);
        assert_eq!(res.presets[0].name, "DB Tunnel");
        assert_eq!(res.presets[0].target, "Android VPS");
    }

    #[test]
    fn test_parse_prompt() {
        let prompt_json = r#"{
            "servers": [
                {
                    "name": "iOS Edge Node",
                    "address": "edge.example.org",
                    "port": 22,
                    "username": "deploy"
                }
            ]
        }"#;
        let res = parse_prompt(prompt_json, "prompt.json").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "iOS Edge Node");
        assert_eq!(res.hosts[0].hostname, "edge.example.org");
        assert_eq!(res.hosts[0].user.as_deref(), Some("deploy"));
        assert!(res.hosts[0].tags.contains(&"mobile:ios".to_string()));
    }

    #[test]
    fn test_parse_putty_reg() {
        let reg = r#"Windows Registry Editor Version 5.00

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\Home%20Lab]
"HostName"="192.168.1.15"
"PortNumber"=dword:00000016
"UserName"="pi"
"#;
        let res = parse_putty(reg, "putty.reg").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "Home Lab");
        assert_eq!(res.hosts[0].hostname, "192.168.1.15");
        assert_eq!(res.hosts[0].port, 22);
        assert_eq!(res.hosts[0].user.as_deref(), Some("pi"));
    }

    #[test]
    fn test_parse_mobaxterm() {
        let moba = r#"
[Bookmarks]
SubRep=MyServers
LabServer=#109#0#10.10.10.10#2222#developer##0#-1#0####
"#;
        let res = parse_mobaxterm(moba, "moba.mxtsessions").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "LabServer");
        assert_eq!(res.hosts[0].hostname, "10.10.10.10");
        assert_eq!(res.hosts[0].port, 2222);
        assert_eq!(res.hosts[0].user.as_deref(), Some("developer"));
    }

    #[test]
    fn test_parse_csv() {
        let csv = "alias,hostname,port,user,tags\nmybox,box.local,22,admin,infra;prod\n";
        let res = parse_csv(csv, "hosts.csv").unwrap();
        assert_eq!(res.hosts.len(), 1);
        assert_eq!(res.hosts[0].alias, "mybox");
        assert_eq!(res.hosts[0].hostname, "box.local");
        assert_eq!(res.hosts[0].user.as_deref(), Some("admin"));
        assert!(res.hosts[0].tags.contains(&"infra".to_string()));
        assert!(res.hosts[0].tags.contains(&"prod".to_string()));
    }

    #[test]
    fn percent_decode_ascii_utf8_and_malformed() {
        assert_eq!(percent_decode("My%20Server"), "My Server");
        assert_eq!(percent_decode("plain"), "plain");
        assert_eq!(percent_decode("caf%C3%A9"), "café");
        assert_eq!(percent_decode("%E2%9C%93ok"), "✓ok");
        assert_eq!(percent_decode("100%"), "100%");
        assert_eq!(percent_decode("%2"), "%2");
        assert_eq!(percent_decode("%zz"), "%zz");
        assert_eq!(percent_decode("%+1"), "%+1", "sign is not a hex digit");
        // Non-UTF-8 input (legacy code pages) falls back to Latin-1.
        assert_eq!(percent_decode("Caf%E9"), "Café");
        assert_eq!(
            percent_decode("é%20%E9"),
            "é é",
            "literal chars survive the fallback"
        );
    }

    #[test]
    fn strip_inline_comment_respects_quotes_and_whitespace() {
        assert_eq!(strip_inline_comment("Host a # note"), "Host a");
        assert_eq!(strip_inline_comment("# whole line"), "");
        assert_eq!(strip_inline_comment("Value a#b"), "Value a#b");
        assert_eq!(strip_inline_comment("Cmd \"x # y\" # z"), "Cmd \"x # y\"");
        assert_eq!(strip_inline_comment("Cmd 'x # y'"), "Cmd 'x # y'");
        assert_eq!(strip_inline_comment("Port 22   "), "Port 22");
    }

    #[test]
    fn test_parse_ssh_uris() {
        let input = "# comment\n\nssh://me@box:2222#My%20Box\nssh://plain.example\nweb.example:8022?identity=~/.ssh/k&tags=a,b,a\n";
        let res = parse_ssh_uris(input, "uris").unwrap();
        assert_eq!(res.format, "ssh_uri");
        assert_eq!(res.hosts.len(), 3);
        let h = &res.hosts[0];
        assert_eq!(
            (
                h.alias.as_str(),
                h.hostname.as_str(),
                h.port,
                h.user.as_deref()
            ),
            ("My Box", "box", 2222, Some("me"))
        );
        let h = &res.hosts[1];
        assert_eq!(
            (h.alias.as_str(), h.port, h.user.as_deref()),
            ("plain.example", 22, None)
        );
        let h = &res.hosts[2];
        assert_eq!(h.port, 8022);
        assert_eq!(h.identity_file.as_deref(), Some("~/.ssh/k"));
        assert_eq!(h.tags, ["imported:uri", "a", "b"]);
    }

    #[test]
    fn ssh_uris_handle_ipv6_and_trailing_slash() {
        let res = parse_ssh_uris(
            "ssh://root@[2001:db8::1]:2200\nssh://[::1]\nssh://fe80::1\nssh://host.example/\n",
            "uris",
        )
        .unwrap();
        let got: Vec<_> = res
            .hosts
            .iter()
            .map(|h| (h.hostname.as_str(), h.port))
            .collect();
        assert_eq!(
            got,
            [
                ("2001:db8::1", 2200),
                ("::1", 22),
                ("fe80::1", 22),
                ("host.example", 22)
            ]
        );
        assert_eq!(res.hosts[0].user.as_deref(), Some("root"));
    }

    #[test]
    fn test_parse_connectbot() {
        let xml = r#"<ConnectBot>
  <host nickname="phone box" username="u" hostname="10.1.1.1" port="2022" />
  <host hostname="bare.example" />
  <host nickname="nohost" hostname="" />
</ConnectBot>"#;
        let res = parse_connectbot(xml, "cb.xml").unwrap();
        assert_eq!(res.hosts.len(), 2);
        assert_eq!(res.hosts[0].alias, "phone box");
        assert_eq!(res.hosts[0].port, 2022);
        assert_eq!(res.hosts[0].user.as_deref(), Some("u"));
        assert_eq!(res.hosts[1].alias, "bare.example");
        assert_eq!(res.hosts[1].port, 22);
    }

    #[test]
    fn csv_tsv_variants_and_errors() {
        let tsv = "Name\tAddress\tLogin\tPort\nweb\t10.0.0.1\tadmin\tnotaport\n\t10.0.0.2\t\t\nonly-name\t\t\t\n";
        let res = parse_csv(tsv, "hosts.tsv").unwrap();
        assert_eq!(res.hosts.len(), 2);
        assert_eq!(res.hosts[0].alias, "web");
        assert_eq!(res.hosts[0].port, 22, "unparsable port falls back to 22");
        assert_eq!(res.hosts[0].user.as_deref(), Some("admin"));
        assert_eq!(res.hosts[1].alias, "10.0.0.2", "alias falls back to host");
        assert_eq!(res.warnings, ["skipped row 4 due to missing host or alias"]);

        assert!(parse_csv("foo,bar\n1,2\n", "x").is_err());
        assert!(parse_csv("\n  \n", "x").unwrap().hosts.is_empty());
    }

    #[test]
    fn detect_format_heuristics() {
        use ImportFormat as F;
        let cases: &[(&str, Option<&str>, F)] = &[
            ("anything", Some("Sessions.MXTSESSIONS"), F::MobaXterm),
            ("anything", Some("putty.reg"), F::Putty),
            (r#"{"connections":[],"identities":[]}"#, None, F::JuiceSsh),
            (r#"{"servers":[]}"#, None, F::Prompt),
            (r#"{"hosts":[]}"#, None, F::Termius),
            (r#"[{"label":"a","address":"h"}]"#, None, F::Termius),
            (r#"[{"name":"a","address":"h"}]"#, None, F::Prompt),
            ("HostName=box\nPortNumber=22\n", None, F::Putty),
            ("[Bookmarks]\nx=#109#0%box%22\n", None, F::MobaXterm),
            (
                "<ConnectBot><host hostname=\"h\"/></ConnectBot>",
                None,
                F::ConnectBot,
            ),
            ("alias,hostname\nweb,10.0.0.1\n", None, F::Csv),
            ("Host web\n  HostName 10.0.0.1\n", None, F::OpenSsh),
            ("  IdentityFile ~/.ssh/k\n", None, F::OpenSsh),
            ("ssh://me@box\n", None, F::SshUri),
            ("", None, F::Csv),
        ];
        for (content, hint, want) in cases {
            assert_eq!(
                detect_format(content, *hint),
                *want,
                "{content:?} / {hint:?}"
            );
        }
    }

    #[test]
    fn parse_import_auto_dispatches() {
        let res = parse_import("ssh://me@box:2200\n", ImportFormat::Auto, None).unwrap();
        assert_eq!(res.format, "ssh_uri");
        assert_eq!(res.source_description, "Input data");
        assert_eq!(res.hosts[0].port, 2200);
    }
}
