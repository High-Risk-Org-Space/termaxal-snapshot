//! Connection diagnostics: actively probes *why* an SSH connection fails and
//! produces ordered, evidence-based findings (resolution, local credentials,
//! DNS, TCP, banner, host key, per-username authentication) plus a root-cause
//! verdict and a concrete fix. Frontends render this instead of generic advice.
//!
//! Probing is deliberately conservative: only usernames that the user already
//! saved (ssh_config, vault) or the local OS user are tried - never guessed
//! names - and at most `MAX_USERS` throwaway handshakes are made.

use std::net::IpAddr;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;
use tokio::net::TcpStream;
use tokio::time::timeout;

use crate::Error;
use crate::ssh::{ConnectOptions, SessionPool};
use crate::target::{self, EngineConfig};
use crate::vault::VaultHost;

const MAX_USERS: usize = 4;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnoseParams {
    pub host: String,
    #[serde(default)]
    pub port: Option<u16>,
    /// Username the failed attempt used / the user wants to test first.
    #[serde(default)]
    pub user: Option<String>,
    #[serde(default)]
    pub identity: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Finding {
    /// Stable step id: target, credentials, dns, tcp, banner, auth:`<user>`, ...
    pub step: String,
    /// ok | warn | fail | info
    pub status: String,
    pub title: String,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DiagnoseReport {
    pub input: String,
    pub resolved_user: String,
    pub user_source: String,
    pub host: String,
    pub port: u16,
    pub findings: Vec<Finding>,
    /// One-line verdict.
    pub root_cause: String,
    /// What to do about it.
    pub recommendation: String,
    /// A saved username that the probe proved can log in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub working_user: Option<String>,
    /// Ordered human-readable steps (troubleshooting directions with results).
    pub directions: Vec<String>,
}

struct Reporter {
    findings: Vec<Finding>,
}

impl Reporter {
    fn add(
        &mut self,
        step: &str,
        status: &str,
        title: &str,
        detail: impl Into<String>,
        fix: Option<String>,
    ) {
        self.findings.push(Finding {
            step: step.into(),
            status: status.into(),
            title: title.into(),
            detail: detail.into(),
            fix,
        });
    }
    fn has_fail(&self, prefix: &str) -> bool {
        self.findings
            .iter()
            .any(|f| f.status == "fail" && f.step.starts_with(prefix))
    }
}

fn local_user() -> Option<String> {
    std::env::var("USER")
        .or_else(|_| std::env::var("LOGNAME"))
        .or_else(|_| std::env::var("USERNAME"))
        .ok()
        .filter(|u| !u.is_empty())
}

fn classify_io(e: &std::io::Error) -> (String, String) {
    use std::io::ErrorKind::*;
    let raw = e.raw_os_error();
    match (e.kind(), raw) {
        (ConnectionRefused, _) => (
            "connection refused".into(),
            "The host is up but nothing accepts connections on this port. Start sshd (`systemctl enable --now sshd`), or check the port number and that a firewall is not REJECTing it.".into(),
        ),
        (TimedOut, _) => (
            "connection timed out".into(),
            "Packets are being dropped (firewall DROP rule, host powered off, or wrong IP). Check the host is online and that port is allowed; for Tailscale hosts run `tailscale status` and `tailscale ping <host>`.".into(),
        ),
        // Kinds cover every platform's errno (EHOSTUNREACH is 113 on Linux but
        // 65 on macOS); the raw codes remain as a fallback.
        (HostUnreachable, _) | (_, Some(113)) => (
            "no route to host".into(),
            "Your machine has no route to that address. Check VPN/Tailscale is connected and the subnet is correct.".into(),
        ),
        (NetworkUnreachable, _) | (_, Some(101)) => (
            "network unreachable".into(),
            "This machine has no network path to that network. Check Wi-Fi/Ethernet/VPN.".into(),
        ),
        (ConnectionReset, _) => (
            "connection reset".into(),
            "Something reset the connection (firewall, fail2ban/IP ban, or sshd limits such as MaxStartups). Wait a few minutes and retry; check server logs.".into(),
        ),
        _ => (e.to_string(), "Check network connectivity and the server address.".into()),
    }
}

fn is_tailscale_ip(ip: &IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            o[0] == 100 && (64..=127).contains(&o[1])
        }
        _ => false,
    }
}

/// Run the full diagnosis. `vault_hosts` are saved vault hosts (empty when the
/// vault is locked/uninitialised).
pub async fn diagnose_connect(
    pool: &SessionPool,
    cfg: &EngineConfig,
    vault_hosts: &[VaultHost],
    p: DiagnoseParams,
) -> DiagnoseReport {
    let mut r = Reporter {
        findings: Vec::new(),
    };
    let mut report = DiagnoseReport {
        input: p.host.clone(),
        ..Default::default()
    };

    // Build the exact input that failed: honour an explicit user/port from the caller.
    let mut input = p.host.clone();
    if let Some(u) = p.user.as_ref().filter(|u| !u.is_empty())
        && !input.contains('@')
    {
        input = format!("{u}@{input}");
    }
    if let Some(port) = p.port {
        let bare = input.rsplit('@').next().unwrap_or(&input);
        if !bare.contains(':') && !bare.starts_with('[') {
            input = format!("{input}:{port}");
        }
    }

    // ---- 1. Target resolution -------------------------------------------------
    let mut target = match target::resolve(&input, cfg) {
        Ok(t) => t,
        Err(e) => {
            r.add(
                "target",
                "fail",
                "Resolve target",
                format!("Could not interpret '{input}': {e}"),
                Some("Fix the host string (format: [user@]host[:port]) or the syntax of ~/.ssh/config.".into()),
            );
            return finish(report, r);
        }
    };

    // Discover any Tailscale peer hostname for this IP so we can match ssh_config/vault entries.
    let mut alt_names: Vec<String> = vec![target.host.clone(), p.host.clone()];
    if let Ok(IpAddr::V4(v4)) = target.host.parse::<IpAddr>()
        && is_tailscale_ip(&IpAddr::V4(v4))
    {
        for (ts_hostname, ts_ip, _) in crate::probe::query_tailscale_peers().await {
            if ts_ip == target.host && !ts_hostname.is_empty() {
                alt_names.push(ts_hostname);
            }
        }
    }

    if target.user_source.starts_with("local OS user") {
        for name in &alt_names {
            if name == &target.host || name == &p.host {
                continue;
            }
            if let Ok(ts_target) = target::resolve(name, cfg)
                && !ts_target.user_source.starts_with("local OS user")
            {
                target.set_user(
                    ts_target.user,
                    format!("{} (via Tailscale peer '{name}')", ts_target.user_source),
                );
                if target.identity_files.is_empty() && !ts_target.identity_files.is_empty() {
                    target.identity_files = ts_target.identity_files;
                }
                break;
            }
        }
    }

    // The vault may hold a better username than the OS default.
    let vault_match = vault_hosts.iter().find(|v| {
        v.user.is_some()
            && alt_names.iter().any(|n| {
                v.hostname.eq_ignore_ascii_case(n)
                    || v.alias.eq_ignore_ascii_case(n)
                    || (n.parse::<IpAddr>().is_err()
                        && v.hostname.parse::<IpAddr>().is_err()
                        && (target::short_label(&v.hostname)
                            .eq_ignore_ascii_case(target::short_label(n))
                            || target::short_label(&v.alias)
                                .eq_ignore_ascii_case(target::short_label(n))))
            })
    });
    if target.user_source.starts_with("local OS user")
        && let Some(v) = vault_match
        && let Some(u) = &v.user
    {
        target.set_user(u.clone(), format!("vault host '{}'", v.alias));
    }

    report.resolved_user = target.user.clone();
    report.user_source = target.user_source.clone();
    report.host = target.host.clone();
    report.port = target.port;

    let (status, detail, fix) = if target.user_source.starts_with("local OS user") {
        (
            "warn",
            format!(
                "no saved username for {}; fell back to local OS user '{}'",
                target.host, target.user
            ),
            Some(format!(
                "Connect as <user>@{} or save `User` in ~/.ssh/config or Vault.",
                target.host
            )),
        )
    } else {
        (
            "ok",
            format!(
                "{}@{}:{} (from {}{}{})",
                target.user,
                target.host,
                target.port,
                target.user_source,
                target
                    .proxy_jump
                    .as_ref()
                    .map(|j| format!("; ProxyJump {j}"))
                    .unwrap_or_default(),
                target
                    .proxy_command
                    .as_ref()
                    .map(|c| format!("; ProxyCommand {c}"))
                    .unwrap_or_default()
            ),
            None,
        )
    };
    r.add("target", status, "Target", detail, fix);

    // Candidate usernames: resolved first, then saved ones for this machine, then local OS user,
    // plus any distinct usernames saved in ssh_config/vault across other hosts in case this is a
    // newly discovered interface IP for one of those machines.
    let mut candidates: Vec<(String, String)> =
        vec![(target.user.clone(), target.user_source.clone())];
    let push = |u: Option<String>, src: String, c: &mut Vec<(String, String)>| {
        if let Some(u) = u.filter(|u| !u.is_empty())
            && !c.iter().any(|(x, _)| *x == u)
        {
            c.push((u, src));
        }
    };
    let all_cfg_entries = target::ssh_config_entries(cfg);
    for e in &all_cfg_entries {
        if alt_names
            .iter()
            .any(|n| e.hostname.eq_ignore_ascii_case(n) || e.alias.eq_ignore_ascii_case(n))
        {
            push(
                e.user.clone(),
                format!("ssh_config entry '{}'", e.alias),
                &mut candidates,
            );
        }
    }
    for v in vault_hosts {
        if alt_names
            .iter()
            .any(|n| v.hostname.eq_ignore_ascii_case(n) || v.alias.eq_ignore_ascii_case(n))
        {
            push(
                v.user.clone(),
                format!("vault host '{}'", v.alias),
                &mut candidates,
            );
        }
    }
    push(local_user(), "local OS user".into(), &mut candidates);
    // Also include other saved usernames from ssh_config/vault (bounded by MAX_USERS) in case the
    // discovered IP belongs to an alias whose HostName was configured with a different interface/DNS.
    for e in &all_cfg_entries {
        push(
            e.user.clone(),
            format!("saved ssh_config Host '{}'", e.alias),
            &mut candidates,
        );
    }
    for v in vault_hosts {
        push(
            v.user.clone(),
            format!("saved vault host '{}'", v.alias),
            &mut candidates,
        );
    }
    candidates.truncate(MAX_USERS);

    // ---- 2. Local credentials -------------------------------------------------
    let mut usable_keys = 0usize;
    let mut encrypted_keys = 0usize;
    if cfg.use_agent {
        match crate::ssh::agent_configured().then_some(()) {
            None => r.add(
                "credentials",
                "warn",
                "ssh-agent",
                "not running (SSH_AUTH_SOCK unset)",
                Some("Start ssh-agent and run `ssh-add`, or configure IdentityFile.".into()),
            ),
            Some(_) => match crate::ssh::agent_identities().await {
                Ok(ids) if ids.is_empty() => r.add(
                    "credentials",
                    "warn",
                    "ssh-agent",
                    "running with no keys loaded",
                    Some("Run `ssh-add` to load your key.".into()),
                ),
                Ok(ids) => {
                    usable_keys += ids.len();
                    r.add(
                        "credentials",
                        "ok",
                        "ssh-agent",
                        format!("{} key(s) loaded", ids.len()),
                        None,
                    );
                }
                Err(e) => r.add(
                    "credentials",
                    "warn",
                    "ssh-agent",
                    e,
                    Some(AGENT_ERROR_HINT.into()),
                ),
            },
        }
    }
    let mut files: Vec<PathBuf> = target.identity_files.clone();
    if let Some(i) = &p.identity {
        files.insert(0, target::expand_tilde(std::path::Path::new(i)));
    }
    if files.is_empty()
        && cfg.default_identities
        && let Some(home) = target::home_dir()
    {
        for n in ["id_ed25519", "id_ecdsa", "id_rsa"] {
            files.push(home.join(".ssh").join(n));
        }
    }
    for f in &files {
        let display_path = crate::redact::redact_path(f);
        if !f.is_file() {
            if target.identity_files.contains(f) {
                r.add(
                    "credentials",
                    "fail",
                    "IdentityFile missing",
                    format!("{display_path} does not exist"),
                    Some("Fix the IdentityFile path in ~/.ssh/config or generate a key.".into()),
                );
            }
            continue;
        }
        match russh::keys::load_secret_key(f, None) {
            Ok(_) => {
                usable_keys += 1;
                let (_, _, warns) = crate::keymgr::check_key_encryption(f);
                let perm: Vec<&String> =
                    warns.iter().filter(|w| w.contains("permissions")).collect();
                r.add(
                    "credentials",
                    if perm.is_empty() { "ok" } else { "warn" },
                    "Key",
                    format!(
                        "{display_path} ready{}",
                        perm.first().map(|w| format!(" ({w})")).unwrap_or_default()
                    ),
                    (!perm.is_empty()).then(|| format!("chmod 600 {display_path}")),
                );
            }
            Err(russh::keys::Error::KeyIsEncrypted) => {
                encrypted_keys += 1;
                r.add(
                    "credentials",
                    "warn",
                    "Key encrypted",
                    format!("{display_path} is passphrase-protected"),
                    Some("Enter its passphrase when prompted, or run `ssh-add`.".into()),
                );
            }
            Err(e) => r.add(
                "credentials",
                "warn",
                "Key unreadable",
                format!("{display_path}: {e}"),
                None,
            ),
        }
    }
    if usable_keys == 0 && encrypted_keys == 0 {
        r.add(
            "credentials",
            "fail",
            "No SSH keys",
            "no keys found in ssh-agent or ~/.ssh/",
            Some("Generate a key (Vault > SSH Keys or `ssh-keygen -t ed25519`) and install it on the server.".into()),
        );
    }

    // ---- 3. Network: DNS, TCP, banner (direct routes only) --------------------
    let routed = target.proxy_jump.is_some() || target.proxy_command.is_some();
    let mut network_ok = true;
    if routed {
        r.add(
            "tcp",
            "info",
            "Network path",
            "Connection goes through ProxyJump/ProxyCommand, so direct TCP/banner checks are skipped; the handshake below exercises the full route.",
            None,
        );
    } else {
        let addr_str = format!("{}:{}", target.host, target.port);
        let ip_literal = target.host.parse::<IpAddr>().ok();
        let host_tags: Vec<String> = vault_hosts
            .iter()
            .filter(|vh| {
                vh.alias.eq_ignore_ascii_case(&p.host)
                    || vh.hostname.eq_ignore_ascii_case(&target.host)
            })
            .flat_map(|vh| vh.tags.iter().cloned())
            .collect();
        let interfaces = crate::probe::detect_interfaces();
        if let Some(mismatch) =
            crate::probe::check_vpn_for_target(&target.host, ip_literal, &host_tags, &interfaces)
        {
            r.add(
                "vpn",
                "fail",
                &format!("{} not connected", mismatch.vpn_name),
                mismatch.reason,
                Some(mismatch.hint),
            );
            network_ok = false;
        }
        let addrs: Vec<std::net::SocketAddr> = if !network_ok {
            Vec::new()
        } else {
            match ip_literal {
                Some(ip) => vec![std::net::SocketAddr::new(ip, target.port)],
                None => match timeout(
                    Duration::from_secs(5),
                    tokio::net::lookup_host(addr_str.clone()),
                )
                .await
                {
                    Ok(Ok(it)) => {
                        let v: Vec<_> = it.collect();
                        if v.is_empty() {
                            r.add(
                                "dns",
                                "fail",
                                "DNS lookup",
                                format!("'{}' resolved to no addresses", target.host),
                                Some("Check the hostname spelling or use the IP address.".into()),
                            );
                            network_ok = false;
                        } else {
                            r.add(
                                "dns",
                                "ok",
                                "DNS lookup",
                                format!(
                                    "{} -> {}",
                                    target.host,
                                    v.iter()
                                        .map(|a| a.ip().to_string())
                                        .collect::<Vec<_>>()
                                        .join(", ")
                                ),
                                None,
                            );
                            if let Some(first_ip) = v.first().map(|a| a.ip())
                                && let Some(mismatch) = crate::probe::check_vpn_for_target(
                                    &target.host,
                                    Some(first_ip),
                                    &host_tags,
                                    &interfaces,
                                )
                            {
                                r.add(
                                    "vpn",
                                    "fail",
                                    &format!("{} not connected", mismatch.vpn_name),
                                    mismatch.reason,
                                    Some(mismatch.hint),
                                );
                                network_ok = false;
                            }
                        }
                        v
                    }
                    Ok(Err(e)) => {
                        r.add("dns", "fail", "DNS lookup", format!("'{}' did not resolve: {e}", target.host), Some("Check the hostname spelling, your DNS/MagicDNS settings, or use the IP address.".into()));
                        network_ok = false;
                        Vec::new()
                    }
                    Err(_) => {
                        r.add(
                            "dns",
                            "fail",
                            "DNS lookup",
                            format!("lookup of '{}' timed out", target.host),
                            Some("Your DNS server is unresponsive; try the IP address.".into()),
                        );
                        network_ok = false;
                        Vec::new()
                    }
                },
            }
        };
        if network_ok && let Some(addr) = addrs.first() {
            let tailscale = is_tailscale_ip(&addr.ip());
            let t0 = Instant::now();
            match timeout(Duration::from_secs(6), TcpStream::connect(addr)).await {
                Ok(Ok(mut s)) => {
                    r.add(
                        "tcp",
                        "ok",
                        "TCP reachability",
                        format!("connected to {addr} in {} ms", t0.elapsed().as_millis()),
                        None,
                    );
                    // Banner
                    let mut buf = [0u8; 255];
                    match timeout(Duration::from_secs(4), s.read(&mut buf)).await {
                        Ok(Ok(n)) if n > 0 => {
                            let text = String::from_utf8_lossy(&buf[..n]);
                            let first = text.lines().next().unwrap_or("").trim().to_string();
                            if first.starts_with("SSH-") {
                                r.add("banner", "ok", "SSH server banner", first, None);
                            } else {
                                network_ok = false;
                                r.add(
                                    "banner",
                                    "fail",
                                    "Not an SSH server",
                                    format!("Port {} answered with '{}' instead of an SSH banner", target.port, first.chars().take(60).collect::<String>()),
                                    Some("Another service is listening on this port. Find the real SSH port (often 22 or a custom one) and connect with host:port.".into()),
                                );
                            }
                        }
                        Ok(Ok(_)) | Ok(Err(_)) => {
                            network_ok = false;
                            r.add("banner", "fail", "Server closed immediately", "The TCP connection was accepted then closed without an SSH banner.", Some("Likely a firewall/tcpwrapper/fail2ban block or sshd MaxStartups. Check the server's auth log and firewall.".into()));
                        }
                        Err(_) => r.add(
                            "banner",
                            "warn",
                            "No SSH banner within 4s",
                            "The port accepts TCP but the server is slow or not speaking SSH.",
                            Some("Server may be overloaded or the service is not SSH.".into()),
                        ),
                    }
                }
                Ok(Err(e)) => {
                    network_ok = false;
                    let (why, fix) = classify_io(&e);
                    let mut fix = fix;
                    if tailscale {
                        fix.push_str(" This is a Tailscale address: verify `tailscale status` shows the peer online and that your ACLs allow port 22.");
                    }
                    r.add(
                        "tcp",
                        "fail",
                        "TCP reachability",
                        format!("{addr}: {why}"),
                        Some(fix),
                    );
                }
                Err(_) => {
                    network_ok = false;
                    let mut fix = "No response within 6s (packets dropped). Check the host is online and the port is allowed through firewalls.".to_string();
                    if tailscale {
                        fix.push_str(" This is a Tailscale address: check `tailscale status`; the peer may be offline or ACL-blocked.");
                    }
                    r.add(
                        "tcp",
                        "fail",
                        "TCP reachability",
                        format!("{addr}: connection timed out"),
                        Some(fix),
                    );
                }
            }
        }
    }

    // ---- 4. Host key + per-username authentication ----------------------------
    let opts = ConnectOptions {
        identity: p.identity.as_ref().map(Into::into),
        trust_host_key: None,
        key_passphrase: None,
    };
    let mut working: Option<(String, String)> = None;
    let mut first_auth_methods: Option<Vec<String>> = None;
    // If the only available keys are passphrase-protected (and none are loaded
    // in ssh-agent), skip probing every candidate username because none can
    // succeed until the user enters the passphrase or loads the key.
    if network_ok && !(usable_keys == 0 && encrypted_keys > 0) {
        for (idx, (user, source)) in candidates.iter().enumerate() {
            let step = format!("auth:{user}");
            match timeout(
                Duration::from_secs(25),
                pool.probe_login(&target, &opts, user),
            )
            .await
            {
                Ok(Ok(accepted)) => {
                    r.add(
                        &step,
                        "ok",
                        &format!("Login as '{user}' works"),
                        format!("accepted {accepted} (from {source})"),
                        if idx == 0 {
                            None
                        } else {
                            Some(format!("Connect as {user}@{}.", target.host))
                        },
                    );
                    if working.is_none() {
                        working = Some((user.clone(), source.clone()));
                    }
                    if idx == 0 {
                        break;
                    }
                }
                Ok(Err(Error::PassphraseRequired { key_path, .. })) => {
                    encrypted_keys += 1;
                    r.add(
                        "credentials",
                        "warn",
                        "Passphrase required",
                        format!("{key_path} is encrypted"),
                        Some("Enter the passphrase when prompted, or run `ssh-add`.".into()),
                    );
                    break;
                }
                Ok(Err(Error::AuthFailed { methods, .. })) => {
                    if idx == 0 {
                        first_auth_methods = Some(methods.clone());
                    }
                    let methods_str = if methods.is_empty() {
                        "unknown".to_string()
                    } else {
                        methods.join(", ")
                    };
                    r.add(
                        &step,
                        "fail",
                        &format!("Tried username '{user}' (from {source})"),
                        format!("rejected (server accepts: {methods_str})"),
                        None,
                    );
                }
                Ok(Err(Error::HostKeyUnknown {
                    fingerprint,
                    algorithm,
                    ..
                })) => {
                    r.add(
                        "hostkey",
                        "fail",
                        "Host key not trusted yet",
                        format!("{algorithm} {fingerprint} is not in known_hosts"),
                        Some("Verify the fingerprint with the server admin, then accept it when connecting.".into()),
                    );
                    break;
                }
                Ok(Err(Error::HostKeyChanged {
                    fingerprint,
                    known_hosts,
                    line,
                    ..
                })) => {
                    r.add(
                        "hostkey",
                        "fail",
                        "HOST KEY CHANGED",
                        format!("Server presents {fingerprint}, conflicting with {known_hosts}:{line}"),
                        Some(format!("If you expect a reinstall/rekey, remove line {line} from {known_hosts}.")),
                    );
                    break;
                }
                Ok(Err(e)) => {
                    let msg = e.to_string();
                    let lower = msg.to_lowercase();
                    let (detail, fix) = if lower.contains("reset")
                        || lower.contains("eof")
                        || lower.contains("disconnect")
                        || lower.contains("closed")
                    {
                        (
                            format!("Server dropped connection: {msg}"),
                            "Check server sshd limits (MaxAuthTries/MaxStartups), fail2ban, or AllowUsers.".to_string(),
                        )
                    } else if lower.contains("kex")
                        || lower.contains("algorithm")
                        || lower.contains("no common")
                    {
                        (
                            format!("Key exchange/algorithm mismatch: {msg}"),
                            "Check server KexAlgorithms/HostKeyAlgorithms with `ssh -vv`."
                                .to_string(),
                        )
                    } else {
                        (msg, "Check server sshd logs for details.".to_string())
                    };
                    r.add(
                        &step,
                        "fail",
                        &format!("Handshake as '{user}' failed"),
                        detail,
                        Some(fix),
                    );
                    break;
                }
                Err(_) => {
                    r.add(
                        &step,
                        "fail",
                        &format!("Handshake as '{user}' timed out"),
                        "No completion within 25s.",
                        Some("Check network route or ProxyJump/ProxyCommand.".into()),
                    );
                    break;
                }
            }
        }
    }

    // ---- 5. Verdict -----------------------------------------------------------
    report.working_user = working.as_ref().map(|(u, _)| u.clone());
    let (root, rec) = verdict(
        &r,
        &target,
        &candidates,
        working.as_ref(),
        first_auth_methods.as_deref(),
        usable_keys,
        encrypted_keys,
        network_ok,
    );
    report.root_cause = root;
    report.recommendation = rec;
    finish(report, r)
}

#[allow(clippy::too_many_arguments)]
fn verdict(
    r: &Reporter,
    target: &target::ResolvedTarget,
    candidates: &[(String, String)],
    working: Option<&(String, String)>,
    methods: Option<&[String]>,
    usable_keys: usize,
    encrypted_keys: usize,
    network_ok: bool,
) -> (String, String) {
    if !network_ok {
        let f = r
            .findings
            .iter()
            .find(|f| f.status == "fail" && matches!(f.step.as_str(), "dns" | "tcp" | "banner"));
        if let Some(f) = f {
            return (
                format!("{}: {}", f.title, f.detail),
                f.fix.clone().unwrap_or_default(),
            );
        }
    }
    if let Some(f) = r.findings.iter().find(|f| f.step == "hostkey") {
        return (
            format!("{}: {}", f.title, f.detail),
            f.fix.clone().unwrap_or_default(),
        );
    }
    if let Some((u, src)) = working {
        if *u != target.user {
            return (
                format!(
                    "Wrong username: tried '{}' (from {}), but '{}' (from {}) works.",
                    target.user, target.user_source, u, src
                ),
                format!(
                    "Connect as {u}@{} or save `User {u}` in ~/.ssh/config.",
                    target.host
                ),
            );
        }
        return (
            format!("Login as '{}' works now.", u),
            "Earlier failure looks transient. Retry the connection.".into(),
        );
    }
    if usable_keys == 0 && encrypted_keys > 0 {
        return (
            "SSH key is passphrase-protected and not loaded in ssh-agent.".into(),
            "Enter the key passphrase when prompted, or load it with `ssh-add`.".into(),
        );
    }
    if usable_keys == 0 {
        return (
            "No usable SSH key found on this machine.".into(),
            "Generate a key (Vault > SSH Keys or `ssh-keygen -t ed25519`) and install it on the server.".into(),
        );
    }
    if let Some(m) = methods
        && !m.is_empty()
        && !m
            .iter()
            .any(|x| x.contains("publickey") || x.contains("public"))
    {
        return (
            format!(
                "Server disables public-key login for '{}' (accepts: {}).",
                target.user,
                m.join(", ")
            ),
            "Enable `PubkeyAuthentication yes` on the server or use an account that allows keys."
                .into(),
        );
    }
    let tested: Vec<String> = candidates.iter().map(|(u, _)| u.clone()).collect();
    if target.user_source.starts_with("local OS user") {
        return (
            format!(
                "No saved username for {} (tried: {}).",
                target.host,
                tested.join(", ")
            ),
            format!(
                "Connect as <user>@{} or save `User` in ~/.ssh/config or Vault.",
                target.host
            ),
        );
    }
    (
        format!(
            "Server rejected all offered keys for '{}' (tried: {}).",
            target.user,
            tested.join(", ")
        ),
        format!(
            "Install your public key on the server (`ssh-copy-id {}@{}`) and check ~/.ssh/authorized_keys.",
            target.user, target.host
        ),
    )
}

fn finish(mut report: DiagnoseReport, r: Reporter) -> DiagnoseReport {
    let mut dirs: Vec<String> = Vec::new();
    if !report.root_cause.is_empty() {
        dirs.push(report.root_cause.clone());
    }
    if !report.recommendation.is_empty() {
        dirs.push(format!("Next step: {}", report.recommendation));
    }
    for f in &r.findings {
        // Skip noisy [INFO] and routine [OK] TCP/banner lines when auth is the issue.
        if f.status == "info" {
            continue;
        }
        let mark = match f.status.as_str() {
            "ok" => "[OK]",
            "fail" => "[FAIL]",
            "warn" => "[WARN]",
            _ => "[INFO]",
        };
        let mut line = format!("{mark} {} — {}", f.title, f.detail);
        if let Some(fix) = &f.fix
            && f.status != "ok"
            && !fix.is_empty()
            && fix != &report.recommendation
        {
            line.push_str(&format!(" ({fix})"));
        }
        dirs.push(line);
    }
    report.directions = dirs;
    let _ = r.has_fail("");
    report.findings = r.findings;
    report
}

#[cfg(windows)]
const AGENT_ERROR_HINT: &str = "Start the built-in Windows OpenSSH agent from an elevated PowerShell \
(`Get-Service ssh-agent | Set-Service -StartupType Automatic; Start-Service ssh-agent`), then `ssh-add`; \
or run Pageant with your key loaded.";
#[cfg(not(windows))]
const AGENT_ERROR_HINT: &str = "Restart the agent or check SSH_AUTH_SOCK.";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tailscale_range() {
        assert!(is_tailscale_ip(&"100.101.219.74".parse().unwrap()));
        assert!(!is_tailscale_ip(&"100.200.0.1".parse().unwrap()));
        assert!(!is_tailscale_ip(&"192.168.1.1".parse().unwrap()));
    }

    #[test]
    fn classifies_io_errors_by_kind() {
        use std::io::{Error, ErrorKind};
        let summary = |k: ErrorKind| classify_io(&Error::from(k)).0;
        assert_eq!(summary(ErrorKind::ConnectionRefused), "connection refused");
        assert_eq!(summary(ErrorKind::TimedOut), "connection timed out");
        assert_eq!(summary(ErrorKind::ConnectionReset), "connection reset");
        // Kind-based, so macOS/Windows errno values are recognised too.
        assert_eq!(summary(ErrorKind::HostUnreachable), "no route to host");
        assert_eq!(
            summary(ErrorKind::NetworkUnreachable),
            "network unreachable"
        );

        let (summary, hint) = classify_io(&Error::other("weird failure"));
        assert_eq!(summary, "weird failure");
        assert!(hint.contains("network connectivity"));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn classifies_linux_errno_values() {
        let s = |code| classify_io(&std::io::Error::from_raw_os_error(code)).0;
        assert_eq!(s(113), "no route to host"); // EHOSTUNREACH
        assert_eq!(s(101), "network unreachable"); // ENETUNREACH
        assert_eq!(s(111), "connection refused"); // ECONNREFUSED
    }

    #[test]
    fn tailscale_range_boundaries() {
        for (ip, want) in [
            ("100.64.0.0", true),
            ("100.127.255.255", true),
            ("100.63.255.255", false),
            ("100.128.0.0", false),
            ("fd7a:115c:a1e0::1", false),
        ] {
            assert_eq!(is_tailscale_ip(&ip.parse().unwrap()), want, "{ip}");
        }
    }

    fn tgt(user: &str, src: &str) -> target::ResolvedTarget {
        target::ResolvedTarget {
            alias: "h".into(),
            user: user.into(),
            host: "h.example".into(),
            port: 22,
            identity_files: vec![],
            proxy_command: None,
            proxy_jump: None,
            known_hosts: PathBuf::from("/dev/null"),
            user_source: src.into(),
            ssh: russh_config::Config::default("h.example"),
        }
    }

    fn finding(step: &str, status: &str, fix: Option<&str>) -> Finding {
        Finding {
            step: step.into(),
            status: status.into(),
            title: format!("T-{step}"),
            detail: "D".into(),
            fix: fix.map(Into::into),
        }
    }

    fn rep(findings: Vec<Finding>) -> Reporter {
        Reporter { findings }
    }

    #[test]
    fn has_fail_matches_prefix_and_status() {
        let r = rep(vec![
            finding("auth:bob", "fail", None),
            finding("dns", "ok", None),
        ]);
        assert!(r.has_fail("auth"));
        assert!(!r.has_fail("dns"));
        assert!(!r.has_fail("tcp"));
    }

    #[test]
    fn verdict_network_failure_wins() {
        let r = rep(vec![finding("tcp", "fail", Some("open port 22"))]);
        let t = tgt("u", "explicit user@host");
        let (cause, fix) = verdict(&r, &t, &[], None, None, 1, 0, false);
        assert_eq!(cause, "T-tcp: D");
        assert_eq!(fix, "open port 22");
    }

    #[test]
    fn verdict_hostkey_finding_reported() {
        let r = rep(vec![finding("hostkey", "fail", Some("fix it"))]);
        let t = tgt("u", "x");
        let (cause, fix) = verdict(&r, &t, &[], None, None, 1, 0, true);
        assert_eq!(cause, "T-hostkey: D");
        assert_eq!(fix, "fix it");
    }

    #[test]
    fn verdict_working_user_cases() {
        let r = rep(vec![]);
        let t = tgt("root", "local OS user");
        let w = ("alice".to_string(), "ssh_config".to_string());
        let (cause, fix) = verdict(&r, &t, &[], Some(&w), None, 1, 0, true);
        assert!(cause.contains("Wrong username"));
        assert!(cause.contains("'root'") && cause.contains("'alice'"));
        assert!(fix.contains("alice@h.example"));

        let same = ("root".to_string(), "x".to_string());
        let (cause, fix) = verdict(&r, &t, &[], Some(&same), None, 1, 0, true);
        assert_eq!(cause, "Login as 'root' works now.");
        assert!(fix.contains("transient"));
    }

    #[test]
    fn verdict_key_availability() {
        let r = rep(vec![]);
        let t = tgt("u", "explicit user@host");
        let (cause, _) = verdict(&r, &t, &[], None, None, 0, 2, true);
        assert!(cause.contains("passphrase-protected"));
        let (cause, _) = verdict(&r, &t, &[], None, None, 0, 0, true);
        assert!(cause.contains("No usable SSH key"));
    }

    #[test]
    fn verdict_pubkey_disabled_and_fallbacks() {
        let r = rep(vec![]);
        let t = tgt("u", "explicit user@host");
        let pw = vec!["password".to_string()];
        let (cause, _) = verdict(&r, &t, &[], None, Some(&pw), 1, 0, true);
        assert!(cause.contains("disables public-key") && cause.contains("password"));

        // publickey offered, or no/empty method list: falls through.
        let pk = vec!["publickey".to_string(), "password".to_string()];
        let cands = vec![("u".to_string(), "explicit".to_string())];
        let (cause, fix) = verdict(&r, &t, &cands, None, Some(&pk), 1, 0, true);
        assert!(cause.contains("rejected all offered keys") && cause.contains("tried: u"));
        assert!(fix.contains("ssh-copy-id u@h.example"));
        let (cause, _) = verdict(&r, &t, &cands, None, Some(&[]), 1, 0, true);
        assert!(cause.contains("rejected all offered keys"));

        let local = tgt("me", "local OS user (default)");
        let (cause, fix) = verdict(&r, &local, &cands, None, None, 1, 0, true);
        assert!(cause.contains("No saved username for h.example"));
        assert!(fix.contains("<user>@h.example"));
    }

    #[test]
    fn finish_builds_directions_and_skips_info() {
        let r = rep(vec![
            finding("target", "info", None),
            finding("tcp", "ok", Some("ignored for ok")),
            finding("auth:u", "fail", Some("do X")),
            finding("auth:v", "warn", Some("same rec")),
            finding("dns", "weird", None),
        ]);
        let report = DiagnoseReport {
            root_cause: "cause".into(),
            recommendation: "same rec".into(),
            ..Default::default()
        };
        let out = finish(report, r);
        assert_eq!(
            out.directions,
            vec![
                "cause".to_string(),
                "Next step: same rec".to_string(),
                "[OK] T-tcp — D".to_string(),
                "[FAIL] T-auth:u — D (do X)".to_string(),
                "[WARN] T-auth:v — D".to_string(),
                "[INFO] T-dns — D".to_string(),
            ]
        );
        assert_eq!(out.findings.len(), 5);
    }

    #[test]
    fn finish_with_empty_verdict_has_no_header_lines() {
        let out = finish(DiagnoseReport::default(), rep(vec![]));
        assert!(out.directions.is_empty());
    }

    #[test]
    fn classifies_refused() {
        let e = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
        assert!(classify_io(&e).0.contains("refused"));
    }
}
