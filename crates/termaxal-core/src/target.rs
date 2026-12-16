//! Host target parsing and resolution against the user's OpenSSH config.
//!
//! Termaxal deliberately reuses `~/.ssh/config` and `~/.ssh/known_hosts`
//! instead of inventing its own host database: every alias that works with
//! `ssh` works with `termaxal`, and trust decisions are shared with OpenSSH.

use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::{Error, Result};

/// Engine-wide settings. Defaults mirror OpenSSH locations.
#[derive(Debug, Clone)]
pub struct EngineConfig {
    /// `None` disables ssh_config lookup.
    pub ssh_config: Option<PathBuf>,
    /// Default known_hosts (overridden per host by `UserKnownHostsFile`).
    pub known_hosts: PathBuf,
    /// Try keys held by `$SSH_AUTH_SOCK`.
    pub use_agent: bool,
    /// Try `~/.ssh/id_{ed25519,ecdsa,rsa}` when no IdentityFile is configured.
    pub default_identities: bool,
    pub connect_timeout: Duration,
    pub keepalive_interval: Duration,
    /// How long an SSH session with no tunnels stays open for reuse.
    pub idle_session_timeout: Duration,
}

impl Default for EngineConfig {
    fn default() -> Self {
        let ssh_dir = home_dir().map(|h| h.join(".ssh"));
        Self {
            ssh_config: ssh_dir.as_ref().map(|d| d.join("config")),
            known_hosts: ssh_dir
                .as_ref()
                .map(|d| d.join("known_hosts"))
                .unwrap_or_else(|| PathBuf::from("known_hosts")),
            use_agent: true,
            default_identities: true,
            connect_timeout: Duration::from_secs(15),
            keepalive_interval: Duration::from_secs(30),
            idle_session_timeout: Duration::from_secs(60),
        }
    }
}

impl EngineConfig {
    /// Defaults plus environment overrides:
    /// `TERMAXAL_SSH_CONFIG` (path or `none`), `TERMAXAL_KNOWN_HOSTS`,
    /// `TERMAXAL_NO_AGENT=1`, `TERMAXAL_IDLE_TIMEOUT` (seconds).
    pub fn from_env() -> Self {
        let mut c = Self::default();
        if let Some(v) = std::env::var_os("TERMAXAL_SSH_CONFIG") {
            c.ssh_config = (v != "none").then(|| PathBuf::from(v));
        }
        if let Some(v) = std::env::var_os("TERMAXAL_KNOWN_HOSTS") {
            c.known_hosts = PathBuf::from(v);
        }
        if std::env::var_os("TERMAXAL_NO_AGENT").is_some_and(|v| v == "1") {
            c.use_agent = false;
        }
        if let Some(secs) = std::env::var("TERMAXAL_IDLE_TIMEOUT")
            .ok()
            .and_then(|s| s.parse().ok())
        {
            c.idle_session_timeout = Duration::from_secs(secs);
        }
        c
    }
}

static HOME_OVERRIDE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// Sets the process-wide home directory override (used by embedded mobile runtimes
/// where `$HOME` is unset or points to read-only `/`).
pub fn set_home_dir(path: PathBuf) {
    let _ = HOME_OVERRIDE.set(path);
}

pub(crate) fn home_dir() -> Option<PathBuf> {
    HOME_OVERRIDE
        .get()
        .cloned()
        .or_else(|| {
            std::env::var_os("TERMAXAL_HOME")
                .filter(|d| !d.is_empty())
                .map(PathBuf::from)
        })
        .or_else(std::env::home_dir)
}

pub(crate) fn expand_tilde(p: &Path) -> PathBuf {
    match p.to_str() {
        Some("~") => home_dir().unwrap_or_else(|| p.to_path_buf()),
        Some(s) if s.starts_with("~/") || (cfg!(windows) && s.starts_with("~\\")) => home_dir()
            .map(|h| h.join(&s[2..]))
            .unwrap_or_else(|| p.to_path_buf()),
        _ => p.to_path_buf(),
    }
}

/// `[user@]host[:port]`, with `[v6addr]:port` bracket syntax.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostSpec {
    pub user: Option<String>,
    pub host: String,
    pub port: Option<u16>,
}

impl HostSpec {
    pub fn parse(input: &str) -> Result<Self> {
        let input = input.trim();
        if input.is_empty() {
            return Err(Error::InvalidParams("empty host".into()));
        }
        let (user, rest) = match input.rsplit_once('@') {
            Some((u, r)) if !u.is_empty() => (Some(u.to_string()), r),
            Some(_) => return Err(Error::InvalidParams(format!("bad host '{input}'"))),
            None => (None, input),
        };
        let (host, port) = if let Some(stripped) = rest.strip_prefix('[') {
            let (h, after) = stripped
                .split_once(']')
                .ok_or_else(|| Error::InvalidParams(format!("unclosed '[' in '{input}'")))?;
            let port = match after.strip_prefix(':') {
                Some(p) => Some(parse_port(p)?),
                None if after.is_empty() => None,
                None => return Err(Error::InvalidParams(format!("bad host '{input}'"))),
            };
            (h.to_string(), port)
        } else if rest.matches(':').count() == 1 {
            let (h, p) = rest.split_once(':').unwrap();
            (h.to_string(), Some(parse_port(p)?))
        } else {
            // Bare hostname, alias, or unbracketed IPv6 literal.
            (rest.to_string(), None)
        };
        if host.is_empty() {
            return Err(Error::InvalidParams(format!("bad host '{input}'")));
        }
        Ok(Self { user, host, port })
    }
}

pub(crate) fn parse_port(s: &str) -> Result<u16> {
    s.parse::<u16>()
        .ok()
        .filter(|p| *p != 0)
        .ok_or_else(|| Error::InvalidParams(format!("bad port '{s}'")))
}

/// A fully resolved SSH destination.
#[derive(Debug, Clone)]
pub struct ResolvedTarget {
    /// What the user typed.
    pub alias: String,
    pub user: String,
    pub host: String,
    pub port: u16,
    pub identity_files: Vec<PathBuf>,
    pub proxy_command: Option<String>,
    /// Comma-separated jump chain, OpenSSH syntax.
    pub proxy_jump: Option<String>,
    pub known_hosts: PathBuf,
    /// Where the username came from: `explicit user@host`, an ssh_config entry,
    /// an ssh_config entry matched via its HostName, the vault, or the local OS
    /// user as a last-resort default (the usual cause of "authentication failed").
    pub user_source: String,
    pub(crate) ssh: russh_config::Config,
}

impl ResolvedTarget {
    /// Pool key: one SSH connection per canonical destination + route.
    pub fn key(&self) -> String {
        let base = format!("{}@{}:{}", self.user, self.host, self.port);
        match &self.proxy_jump {
            Some(j) => format!("{base} via {j}"),
            None => base,
        }
    }

    pub fn set_user(&mut self, user: impl Into<String>, source: impl Into<String>) {
        let u = user.into();
        self.user = u.clone();
        self.ssh.user = Some(u);
        self.user_source = source.into();
    }

    pub fn display(&self) -> String {
        format!("{}@{}:{}", self.user, self.host, self.port)
    }
}

/// Saved `Host` entries from the configured ssh_config and sibling `config.d`/`conf.d`
/// directories (matching `scan_desktop` discovery).
pub fn ssh_config_entries(cfg: &EngineConfig) -> Vec<crate::vault::VaultHost> {
    let mut hosts = Vec::new();
    if let Some(path) = cfg.ssh_config.as_ref().filter(|p| p.is_file()) {
        if let Ok(c) = std::fs::read_to_string(path)
            && let Ok(res) = crate::importer::parse_openssh(&c, &path.display().to_string())
        {
            hosts.extend(res.hosts);
        }
        if let Some(ssh_dir) = path.parent() {
            for sub_dir_name in &["config.d", "conf.d"] {
                let sub_d = ssh_dir.join(sub_dir_name);
                if sub_d.is_dir()
                    && let Ok(entries) = std::fs::read_dir(&sub_d)
                {
                    for entry in entries.flatten() {
                        let p = entry.path();
                        if p.is_file()
                            && let Ok(c) = std::fs::read_to_string(&p)
                            && let Ok(res) =
                                crate::importer::parse_openssh(&c, &p.display().to_string())
                        {
                            for h in res.hosts {
                                if !hosts.iter().any(|ex| ex.alias == h.alias) {
                                    hosts.push(h);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    hosts
}

pub(crate) fn short_label(s: &str) -> &str {
    s.split('.').next().unwrap_or(s)
}

/// Locate a saved entry that describes the same machine (matching `HostName`,
/// alias, or short Tailscale/DNS prefix case-insensitively) and carries a `User`.
fn find_entry_for_host<'a>(
    entries: &'a [crate::vault::VaultHost],
    host: &str,
    port: Option<u16>,
) -> Option<&'a crate::vault::VaultHost> {
    let host_short = short_label(host);
    // 1. Exact match on hostname or alias
    if let Some(e) = entries.iter().find(|e| {
        e.user.is_some()
            && (e.hostname.eq_ignore_ascii_case(host) || e.alias.eq_ignore_ascii_case(host))
            && port.is_none_or(|p| p == e.port)
    }) {
        return Some(e);
    }
    // 2. Match short DNS label (e.g. Tailscale MagicDNS `box.tailnet.ts.net` <-> `box`)
    if host.parse::<std::net::IpAddr>().is_err() && !host_short.is_empty() {
        entries.iter().find(|e| {
            e.user.is_some()
                && e.hostname.parse::<std::net::IpAddr>().is_err()
                && (short_label(&e.hostname).eq_ignore_ascii_case(host_short)
                    || short_label(&e.alias).eq_ignore_ascii_case(host_short))
                && port.is_none_or(|p| p == e.port)
        })
    } else {
        None
    }
}

pub fn resolve(input: &str, cfg: &EngineConfig) -> Result<ResolvedTarget> {
    let spec = HostSpec::parse(input)?;
    let parse_cfg = |path: &Path, name: &str| -> Result<russh_config::Config> {
        match russh_config::parse_path(path, name) {
            Ok(c) => Ok(c),
            Err(russh_config::Error::HostNotFound) => Ok(russh_config::Config::default(name)),
            Err(e) => {
                let msg = match e {
                    russh_config::Error::Io(io) => io.to_string(),
                    other => other.to_string(),
                };
                Err(Error::Other(format!(
                    "failed to read {}: {msg}",
                    path.display()
                )))
            }
        }
    };
    let mut ssh = match &cfg.ssh_config {
        Some(path) if path.is_file() => parse_cfg(path, &spec.host)?,
        _ => russh_config::Config::default(&spec.host),
    };
    let mut user_source = String::new();
    let has_cfg_user = || ssh.user.is_some() || ssh.host_config.user.is_some();
    // Connecting by raw IP/hostname (e.g. from network discovery) must still honour
    // the username saved for that machine in ssh_config, not the local OS user.
    if spec.user.is_none()
        && !has_cfg_user()
        && let Some(path) = cfg.ssh_config.as_ref().filter(|p| p.is_file())
    {
        let entries = ssh_config_entries(cfg);
        if let Some(entry) = find_entry_for_host(&entries, &spec.host, spec.port)
            && let Ok(mut c) = parse_cfg(path, &entry.alias)
        {
            // Preserve the address the caller explicitly asked to connect to
            c.host_name = spec.host.clone();
            c.host_config.hostname = Some(spec.host.clone());
            if c.user.is_none() && c.host_config.user.is_none() {
                c.user = entry.user.clone();
            }
            if c.host_config.identity_file.is_none()
                && let Some(idf) = &entry.identity_file
            {
                c.host_config.identity_file = Some(vec![PathBuf::from(idf)]);
            }
            ssh = c;
            user_source = format!("ssh_config entry '{}' (matched by HostName)", entry.alias);
        }
    }
    // Explicit `user@` / `:port` beat ssh_config, as with OpenSSH.
    if let Some(u) = &spec.user {
        ssh.user = Some(u.clone());
        user_source = "explicit user@host".into();
    } else if user_source.is_empty() {
        user_source = if ssh.user.is_some() || ssh.host_config.user.is_some() {
            format!("ssh_config Host '{}'", spec.host)
        } else {
            "local OS user (default - no saved username for this host)".into()
        };
    }
    if let Some(p) = spec.port {
        ssh.host_config.port = Some(p);
    }
    let hc = &ssh.host_config;
    let identity_files = hc
        .identity_file
        .clone()
        .unwrap_or_default()
        .iter()
        .map(|p| expand_tilde(p))
        .collect();
    let known_hosts = hc
        .user_known_hosts_file
        .as_deref()
        .map(expand_tilde)
        .unwrap_or_else(|| cfg.known_hosts.clone());
    let proxy_jump = hc
        .proxy_jump
        .clone()
        .filter(|j| !j.is_empty() && !j.eq_ignore_ascii_case("none"));
    let proxy_command = hc
        .proxy_command
        .clone()
        .filter(|c| !c.is_empty() && !c.eq_ignore_ascii_case("none"));
    Ok(ResolvedTarget {
        alias: input.to_string(),
        user: ssh.user(),
        host: ssh.host().to_string(),
        port: ssh.port(),
        identity_files,
        proxy_command,
        proxy_jump,
        known_hosts,
        user_source,
        ssh,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(u: Option<&str>, h: &str, p: Option<u16>) -> HostSpec {
        HostSpec {
            user: u.map(Into::into),
            host: h.into(),
            port: p,
        }
    }

    #[test]
    fn parses_host_specs() {
        assert_eq!(HostSpec::parse("box").unwrap(), spec(None, "box", None));
        assert_eq!(
            HostSpec::parse("me@box:2222").unwrap(),
            spec(Some("me"), "box", Some(2222))
        );
        assert_eq!(
            HostSpec::parse("[::1]:22").unwrap(),
            spec(None, "::1", Some(22))
        );
        assert_eq!(
            HostSpec::parse("fe80::1").unwrap(),
            spec(None, "fe80::1", None)
        );
        assert_eq!(
            HostSpec::parse("a@b@host").unwrap(),
            spec(Some("a@b"), "host", None)
        );
        assert!(HostSpec::parse("box:0").is_err());
        assert!(HostSpec::parse("box:http").is_err());
        assert!(HostSpec::parse("@box").is_err());
        assert!(HostSpec::parse("").is_err());
    }

    #[test]
    fn resolves_against_ssh_config() {
        let dir = tempfile::tempdir().unwrap();
        let cfg_path = dir.path().join("config");
        std::fs::write(
            &cfg_path,
            "Host gpu\n  HostName 10.0.0.5\n  User ml\n  Port 2200\n  IdentityFile ~/.ssh/gpu_key\n  ProxyJump bastion\n",
        )
        .unwrap();
        let cfg = EngineConfig {
            ssh_config: Some(cfg_path),
            ..Default::default()
        };
        let t = resolve("gpu", &cfg).unwrap();
        assert_eq!(
            (t.user.as_str(), t.host.as_str(), t.port),
            ("ml", "10.0.0.5", 2200)
        );
        assert_eq!(t.proxy_jump.as_deref(), Some("bastion"));
        assert!(t.identity_files[0].ends_with(".ssh/gpu_key"));
        assert!(!t.identity_files[0].starts_with("~"));

        // Explicit user/port override config.
        let t = resolve("root@gpu:22", &cfg).unwrap();
        assert_eq!((t.user.as_str(), t.port), ("root", 22));

        // Connecting by raw address picks up the User saved for that HostName.
        let t = resolve("10.0.0.5", &cfg).unwrap();
        assert_eq!(t.user, "ml");
        assert!(t.user_source.contains("HostName"));

        // Unknown hosts pass through untouched.
        let t = resolve("other.example:2022", &cfg).unwrap();
        assert_eq!((t.host.as_str(), t.port), ("other.example", 2022));
        assert!(t.proxy_jump.is_none());
    }

    #[test]
    fn strips_inline_comments_in_ssh_config() {
        let dir = tempfile::tempdir().unwrap();
        let cfg_path = dir.path().join("config");
        std::fs::write(
            &cfg_path,
            concat!(
                "Host fedora   # main workstation\n",
                "  HostName 10.0.0.42   # tailscale ip\n",
                "  User alice                   # Put your server username here\n",
                "  Port 2222 # custom port\n",
                "  IdentityFile ~/.ssh/id_ed25519 # primary key\n",
            ),
        )
        .unwrap();
        let cfg = EngineConfig {
            ssh_config: Some(cfg_path),
            ..Default::default()
        };
        let t = resolve("fedora", &cfg).unwrap();
        assert_eq!(
            (t.user.as_str(), t.host.as_str(), t.port),
            ("alice", "10.0.0.42", 2222)
        );
        assert!(t.identity_files[0].ends_with(".ssh/id_ed25519"));

        let entries = ssh_config_entries(&cfg);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].alias, "fedora");
        assert_eq!(entries[0].hostname, "10.0.0.42");
        assert_eq!(entries[0].user.as_deref(), Some("alice"));
        assert_eq!(entries[0].port, 2222);
        assert_eq!(
            entries[0].identity_file.as_deref(),
            Some("~/.ssh/id_ed25519")
        );
    }

    #[test]
    fn host_spec_edge_cases() {
        assert_eq!(
            HostSpec::parse("  me@box  ").unwrap(),
            spec(Some("me"), "box", None),
            "surrounding whitespace is trimmed"
        );
        assert_eq!(HostSpec::parse("[::1]").unwrap(), spec(None, "::1", None));
        assert_eq!(
            HostSpec::parse("root@[2001:db8::1]:2200").unwrap(),
            spec(Some("root"), "2001:db8::1", Some(2200))
        );
        for bad in [
            "[::1",
            "[::1]x",
            "[::1]:",
            "[]:22",
            "box:",
            ":22",
            "me@",
            "box:65536",
        ] {
            assert!(HostSpec::parse(bad).is_err(), "{bad} should be rejected");
        }
    }

    #[test]
    fn target_parse_port_bounds() {
        assert_eq!(parse_port("22").unwrap(), 22);
        assert_eq!(parse_port("65535").unwrap(), 65535);
        assert!(parse_port("0").is_err());
        assert!(parse_port("65536").is_err());
        assert!(parse_port("").is_err());
        assert_eq!(
            parse_port("x").unwrap_err().to_string(),
            "invalid parameter: bad port 'x'"
        );
    }

    #[test]
    fn short_label_takes_first_dns_label() {
        assert_eq!(short_label("box.tailnet.ts.net"), "box");
        assert_eq!(short_label("box"), "box");
        assert_eq!(short_label(""), "");
        assert_eq!(short_label(".x"), "");
    }

    #[test]
    fn expand_tilde_leaves_other_paths_alone() {
        for p in ["/etc/ssh", "rel/key", "~user/key", "a~/b"] {
            assert_eq!(expand_tilde(Path::new(p)), PathBuf::from(p));
        }
        if let Some(h) = home_dir() {
            assert_eq!(expand_tilde(Path::new("~")), h);
            assert_eq!(expand_tilde(Path::new("~/.ssh/id")), h.join(".ssh/id"));
        }
    }

    fn vh(alias: &str, hostname: &str, port: u16, user: Option<&str>) -> crate::vault::VaultHost {
        crate::vault::VaultHost {
            alias: alias.into(),
            hostname: hostname.into(),
            port,
            user: user.map(Into::into),
            identity_file: None,
            tags: Vec::new(),
        }
    }

    #[test]
    fn find_entry_matches_hostname_alias_and_short_label() {
        let entries = vec![
            vh("nouser", "10.0.0.9", 22, None),
            vh("gpu", "10.0.0.5", 2200, Some("ml")),
            vh("box", "box.tailnet.ts.net", 22, Some("alice")),
        ];
        // Exact HostName / alias, case-insensitive; entries without User are skipped.
        assert_eq!(
            find_entry_for_host(&entries, "10.0.0.5", None)
                .unwrap()
                .alias,
            "gpu"
        );
        assert_eq!(
            find_entry_for_host(&entries, "GPU", None).unwrap().alias,
            "gpu"
        );
        assert!(find_entry_for_host(&entries, "10.0.0.9", None).is_none());
        // Port must agree when given.
        assert!(find_entry_for_host(&entries, "10.0.0.5", Some(22)).is_none());
        assert!(find_entry_for_host(&entries, "10.0.0.5", Some(2200)).is_some());
        // Short-label match (MagicDNS name <-> bare name) only for DNS names.
        assert_eq!(
            find_entry_for_host(&entries, "box.other.example", None)
                .unwrap()
                .alias,
            "box"
        );
        assert!(find_entry_for_host(&entries, "10.0.0.55", None).is_none());
        assert!(find_entry_for_host(&entries, "unknown", None).is_none());
    }

    #[test]
    fn pool_key_includes_jump_route() {
        let dir = tempfile::tempdir().unwrap();
        let cfg_path = dir.path().join("config");
        std::fs::write(
            &cfg_path,
            "Host gpu\n  HostName 10.0.0.5\n  User ml\n  ProxyJump bastion\nHost web\n  HostName 10.0.0.6\n  User www\n",
        )
        .unwrap();
        let cfg = EngineConfig {
            ssh_config: Some(cfg_path),
            ..Default::default()
        };
        let t = resolve("gpu", &cfg).unwrap();
        assert_eq!(t.display(), "ml@10.0.0.5:22");
        assert_eq!(t.key(), "ml@10.0.0.5:22 via bastion");
        let mut t = resolve("web", &cfg).unwrap();
        assert_eq!(t.key(), "www@10.0.0.6:22");
        t.set_user("root", "test");
        assert_eq!(t.key(), "root@10.0.0.6:22");
        assert_eq!(t.user_source, "test");
    }

    #[test]
    fn ssh_config_entries_merges_config_d_without_duplicates() {
        let dir = tempfile::tempdir().unwrap();
        let cfg_path = dir.path().join("config");
        std::fs::write(&cfg_path, "Host a\n  HostName 1.1.1.1\n  User u\n").unwrap();
        let d = dir.path().join("config.d");
        std::fs::create_dir(&d).unwrap();
        std::fs::write(
            d.join("extra"),
            "Host a\n  HostName 9.9.9.9\nHost b\n  HostName 2.2.2.2\n",
        )
        .unwrap();
        let cfg = EngineConfig {
            ssh_config: Some(cfg_path),
            ..Default::default()
        };
        let entries = ssh_config_entries(&cfg);
        let aliases: Vec<_> = entries.iter().map(|e| e.alias.as_str()).collect();
        assert_eq!(aliases, ["a", "b"]);
        assert_eq!(entries[0].hostname, "1.1.1.1", "main config wins");

        let none = EngineConfig {
            ssh_config: None,
            ..Default::default()
        };
        assert!(ssh_config_entries(&none).is_empty());
    }
}
