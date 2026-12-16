//! Tunnel router: local (`-L`), remote (`-R`) and dynamic SOCKS5 (`-D`)
//! forwards with shared listeners, refcounted leases, port fallback and live
//! throughput counters.

use std::collections::HashMap;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use russh::Channel;
use russh::client::Msg;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio::task::{JoinHandle, JoinSet};
use tracing::{debug, info, warn};

use crate::protocol::{
    DaemonStatus, ReleaseResult, ShellInfo, ShellKillParams, ShellOpenParams, ShellOpenResult,
    ShellResizeParams, TunnelInfo, TunnelKind, TunnelUpParams, TunnelUpResult,
};
use crate::shell::{ShellManager, ShellSession};
use crate::ssh::{ConnectOptions, SecretString, Session, SessionPool};
use crate::target::{self, EngineConfig, ResolvedTarget};
use crate::{Error, Result, now_unix};

/// Identifies an IPC connection that owns connection-scoped leases.
pub type OwnerId = u64;

#[derive(Default)]
struct Stats {
    active: AtomicU64,
    total: AtomicU64,
    failed: AtomicU64,
    up: AtomicU64,
    down: AtomicU64,
}

struct Tunnel {
    id: u64,
    kind: TunnelKind,
    target: ResolvedTarget,
    opts: ConnectOptions,
    remote_host: String,
    remote_port: u16,
    bind: String,
    local_port: u16,
    requested_port: u16,
    port_reassigned: bool,
    created_at: u64,
    stats: Stats,
    last_error: Mutex<Option<String>>,
    accept_task: Mutex<Option<JoinHandle<()>>>,
    remote_session: Mutex<Option<Arc<Session>>>,
}

impl Tunnel {
    fn matches(&self, target_key: &str, p: &TunnelUpParams) -> bool {
        if self.kind != p.kind || self.target.key() != target_key || self.bind != p.bind {
            return false;
        }
        match self.kind {
            TunnelKind::Local => {
                self.remote_host == p.remote_host
                    && self.remote_port == p.remote_port
                    && self.local_port_matches(p)
            }
            TunnelKind::Dynamic => self.local_port_matches(p),
            TunnelKind::Remote => {
                self.remote_host == p.remote_host
                    && (p.remote_port == 0 || self.remote_port == p.remote_port)
                    && Some(self.local_port) == p.local_port
            }
        }
    }

    fn local_port_matches(&self, p: &TunnelUpParams) -> bool {
        match p.local_port {
            None | Some(0) => true,
            Some(lp) => {
                lp == self.local_port
                    || (!p.strict_port && self.requested_port != 0 && lp == self.requested_port)
            }
        }
    }

    fn stop(&self) {
        if let Some(t) = self.accept_task.lock().unwrap().take() {
            // Dropping the accept loop drops its JoinSet, which aborts every
            // in-flight connection of this tunnel.
            t.abort();
        }
        if let Some(session) = self.remote_session.lock().unwrap().take() {
            let bind_addr = self.remote_host.clone();
            let port = self.remote_port;
            tokio::spawn(async move {
                session.stop_remote_forward(&bind_addr, port).await;
            });
        }
    }
}

struct Lease {
    tunnel_id: u64,
    owner: Option<OwnerId>,
}

#[derive(Default)]
struct State {
    tunnels: HashMap<u64, Arc<Tunnel>>,
    leases: HashMap<u64, Lease>,
    next_tunnel: u64,
    next_lease: u64,
}

impl State {
    fn info(&self, t: &Tunnel) -> TunnelInfo {
        let (mut leases, mut persistent) = (0, 0);
        for l in self.leases.values().filter(|l| l.tunnel_id == t.id) {
            leases += 1;
            if l.owner.is_none() {
                persistent += 1;
            }
        }
        TunnelInfo {
            id: t.id,
            kind: t.kind,
            host: t.target.display(),
            alias: t.target.alias.clone(),
            remote_host: t.remote_host.clone(),
            remote_port: t.remote_port,
            bind: t.bind.clone(),
            local_port: t.local_port,
            port_reassigned: t.port_reassigned,
            leases,
            persistent_leases: persistent,
            active_connections: t.stats.active.load(Ordering::Relaxed),
            total_connections: t.stats.total.load(Ordering::Relaxed),
            failed_connections: t.stats.failed.load(Ordering::Relaxed),
            bytes_up: t.stats.up.load(Ordering::Relaxed),
            bytes_down: t.stats.down.load(Ordering::Relaxed),
            created_at: t.created_at,
            last_error: t.last_error.lock().unwrap().clone(),
        }
    }

    fn add_lease(&mut self, tunnel_id: u64, owner: Option<OwnerId>) -> u64 {
        self.next_lease += 1;
        let id = self.next_lease;
        self.leases.insert(id, Lease { tunnel_id, owner });
        id
    }

    fn lease_count(&self, tunnel_id: u64) -> usize {
        self.leases
            .values()
            .filter(|l| l.tunnel_id == tunnel_id)
            .count()
    }
}

/// The embeddable connection engine. One per process (daemon or app).
pub struct Engine {
    pub(crate) pool: Arc<SessionPool>,
    state: Mutex<State>,
    pub shell_mgr: Arc<ShellManager>,
    pub vault_mgr: Arc<crate::vault::VaultManager>,
    started: Instant,
}

impl Engine {
    pub fn new(cfg: EngineConfig) -> Arc<Self> {
        Self::with_vault(cfg, crate::paths::vault_path())
    }

    pub fn with_vault(cfg: EngineConfig, vault_path: std::path::PathBuf) -> Arc<Self> {
        Arc::new(Self {
            pool: Arc::new(SessionPool::new(Arc::new(cfg))),
            state: Mutex::new(State::default()),
            shell_mgr: Arc::new(ShellManager::new()),
            vault_mgr: Arc::new(crate::vault::VaultManager::new(vault_path)),
            started: Instant::now(),
        })
    }

    pub fn config(&self) -> &EngineConfig {
        self.pool.config()
    }

    /// Resolve a target against ssh_config (including reverse HostName/Tailscale
    /// peer lookup) and, if no username was found there, fall back to a matching
    /// vault entry before using the local OS user.
    pub async fn resolve_target(&self, host_input: &str) -> Result<ResolvedTarget> {
        let mut target = target::resolve(host_input, self.config())?;

        // 0. If host_input matched a VaultHost by alias (and wasn't already redirected by ssh_config),
        //    re-resolve using the VaultHost's real hostname/port so aliases saved only in the Vault
        //    connect without requiring an ~/.ssh/config entry or DNS entry for the alias.
        if let Some(v) = self
            .vault_hosts()
            .into_iter()
            .find(|v| v.alias.eq_ignore_ascii_case(&target.host) && !v.hostname.is_empty())
        {
            let explicit_spec = target::HostSpec::parse(host_input).ok();
            let effective_user = explicit_spec
                .as_ref()
                .and_then(|s| s.user.clone())
                .or_else(|| v.user.clone());
            let effective_port = explicit_spec
                .as_ref()
                .and_then(|s| s.port)
                .unwrap_or(v.port);
            let rewritten = match &effective_user {
                Some(u) if !u.is_empty() => format!("{u}@{}:{}", v.hostname, effective_port),
                _ => format!("{}:{}", v.hostname, effective_port),
            };
            if let Ok(mut vault_target) = target::resolve(&rewritten, self.config()) {
                if explicit_spec
                    .as_ref()
                    .and_then(|s| s.user.as_ref())
                    .is_none()
                    && let Some(u) = &v.user
                {
                    vault_target.set_user(u.clone(), format!("vault host '{}'", v.alias));
                }
                if vault_target.identity_files.is_empty()
                    && let Some(idf) = &v.identity_file
                {
                    vault_target.identity_files =
                        vec![target::expand_tilde(std::path::Path::new(idf))];
                }
                return Ok(vault_target);
            }
        }

        if !target.user_source.starts_with("local OS user") {
            return Ok(target);
        }

        // 1. Check if the target is a Tailscale IP whose peer hostname matches an ssh_config or vault entry.
        let mut alt_names: Vec<String> = vec![target.host.clone(), host_input.to_string()];
        if let Ok(std::net::IpAddr::V4(v4)) = target.host.parse::<std::net::IpAddr>() {
            let o = v4.octets();
            if o[0] == 100 && (64..=127).contains(&o[1]) {
                for (ts_hostname, ts_ip, _) in crate::probe::query_tailscale_peers().await {
                    if ts_ip == target.host && !ts_hostname.is_empty() {
                        alt_names.push(ts_hostname);
                    }
                }
            }
        }

        // Try resolving any discovered Tailscale peer hostname against ssh_config
        for name in &alt_names {
            if name == &target.host || name == host_input {
                continue;
            }
            if let Ok(ts_target) = target::resolve(name, self.config())
                && !ts_target.user_source.starts_with("local OS user")
            {
                target.set_user(
                    ts_target.user,
                    format!("{} (via Tailscale peer '{name}')", ts_target.user_source),
                );
                if target.identity_files.is_empty() && !ts_target.identity_files.is_empty() {
                    target.identity_files = ts_target.identity_files;
                }
                return Ok(target);
            }
        }

        // 2. Check unlocked vault hosts (matching IP, hostname, alias, or Tailscale peer name)
        if let Some(v) = self.vault_hosts().into_iter().find(|v| {
            v.user.is_some()
                && alt_names.iter().any(|n| {
                    v.hostname.eq_ignore_ascii_case(n)
                        || v.alias.eq_ignore_ascii_case(n)
                        || (n.parse::<std::net::IpAddr>().is_err()
                            && v.hostname.parse::<std::net::IpAddr>().is_err()
                            && (target::short_label(&v.hostname)
                                .eq_ignore_ascii_case(target::short_label(n))
                                || target::short_label(&v.alias)
                                    .eq_ignore_ascii_case(target::short_label(n))))
                })
        }) {
            if let Some(u) = v.user {
                target.set_user(u, format!("vault host '{}'", v.alias));
            }
            if target.identity_files.is_empty()
                && let Some(idf) = &v.identity_file
            {
                target.identity_files = vec![target::expand_tilde(std::path::Path::new(idf))];
            }
        }

        Ok(target)
    }

    pub async fn tunnel_up(
        self: &Arc<Self>,
        mut p: TunnelUpParams,
        owner: Option<OwnerId>,
    ) -> Result<TunnelUpResult> {
        match p.kind {
            TunnelKind::Local => {
                if p.remote_port == 0 {
                    return Err(Error::InvalidParams("remote_port must be 1-65535".into()));
                }
                if p.remote_host.is_empty() {
                    return Err(Error::InvalidParams("remote_host is empty".into()));
                }
            }
            TunnelKind::Dynamic => {
                p.remote_host = "socks5".into();
                p.remote_port = 0;
            }
            TunnelKind::Remote => {
                if p.local_port.unwrap_or(0) == 0 {
                    return Err(Error::InvalidParams(
                        "local_port must be 1-65535 for remote (-R) forwarding".into(),
                    ));
                }
                if p.remote_host.is_empty() {
                    p.remote_host = "localhost".into();
                }
            }
        }

        let target = self.resolve_target(&p.host).await?;
        let key = target.key();
        let owner = if p.persist { None } else { owner };

        if let Some(r) = self.reuse(&key, &p, owner) {
            return Ok(r);
        }

        let opts = ConnectOptions {
            identity: p.identity.as_ref().map(Into::into),
            trust_host_key: p.trust_host_key.clone(),
            key_passphrase: p.key_passphrase.as_deref().map(SecretString::new),
        };
        // Connect eagerly so host-key/auth problems reach the caller now,
        // not on the first forwarded connection.
        let session = self.pool.get(&target, &opts).await?;

        if p.kind == TunnelKind::Remote {
            return self.remote_tunnel_up(target, session, opts, p, owner).await;
        }

        let requested = p.local_port.unwrap_or(0);
        let (listener, reassigned) = bind_listener(&p.bind, requested, p.strict_port).await?;
        let local_port = listener.local_addr()?.port();

        let mut st = self.state.lock().unwrap();
        // Lost a race against an identical request: share theirs.
        if let Some(existing) = st.tunnels.values().find(|t| t.matches(&key, &p)).cloned() {
            drop(listener);
            let lease_id = st.add_lease(existing.id, owner);
            return Ok(TunnelUpResult {
                lease_id,
                created: false,
                tunnel: st.info(&existing),
            });
        }
        st.next_tunnel += 1;
        let tunnel = Arc::new(Tunnel {
            id: st.next_tunnel,
            kind: p.kind,
            target,
            opts: ConnectOptions {
                identity: opts.identity,
                trust_host_key: None,
                key_passphrase: None,
            },
            remote_host: p.remote_host.clone(),
            remote_port: p.remote_port,
            bind: p.bind.clone(),
            local_port,
            requested_port: requested,
            port_reassigned: reassigned,
            created_at: now_unix(),
            stats: Stats::default(),
            last_error: Mutex::new(None),
            accept_task: Mutex::new(None),
            remote_session: Mutex::new(None),
        });
        let task = tokio::spawn(accept_loop(listener, tunnel.clone(), self.pool.clone()));
        *tunnel.accept_task.lock().unwrap() = Some(task);
        st.tunnels.insert(tunnel.id, tunnel.clone());
        let lease_id = st.add_lease(tunnel.id, owner);
        info!(
            "tunnel {} ({}) up: {}:{} -> {} -> {}:{}",
            tunnel.id,
            tunnel.kind.flag(),
            tunnel.bind,
            local_port,
            tunnel.target.display(),
            tunnel.remote_host,
            tunnel.remote_port
        );
        Ok(TunnelUpResult {
            lease_id,
            created: true,
            tunnel: st.info(&tunnel),
        })
    }

    async fn remote_tunnel_up(
        self: &Arc<Self>,
        target: ResolvedTarget,
        session: Arc<Session>,
        opts: ConnectOptions,
        p: TunnelUpParams,
        owner: Option<OwnerId>,
    ) -> Result<TunnelUpResult> {
        let local_port = p.local_port.unwrap();
        let (actual_remote_port, rx) = session
            .start_remote_forward(&p.remote_host, p.remote_port)
            .await?;

        let mut st = self.state.lock().unwrap();
        st.next_tunnel += 1;
        let tunnel = Arc::new(Tunnel {
            id: st.next_tunnel,
            kind: TunnelKind::Remote,
            target,
            opts: ConnectOptions {
                identity: opts.identity,
                trust_host_key: None,
                key_passphrase: None,
            },
            remote_host: p.remote_host.clone(),
            remote_port: actual_remote_port,
            bind: p.bind.clone(),
            local_port,
            requested_port: local_port,
            port_reassigned: false,
            created_at: now_unix(),
            stats: Stats::default(),
            last_error: Mutex::new(None),
            accept_task: Mutex::new(None),
            remote_session: Mutex::new(Some(session)),
        });
        let task = tokio::spawn(remote_accept_loop(rx, tunnel.clone()));
        *tunnel.accept_task.lock().unwrap() = Some(task);
        st.tunnels.insert(tunnel.id, tunnel.clone());
        let lease_id = st.add_lease(tunnel.id, owner);
        info!(
            "tunnel {} (-R) up: {} {}:{} -> {}:{}",
            tunnel.id,
            tunnel.target.display(),
            tunnel.remote_host,
            tunnel.remote_port,
            tunnel.bind,
            tunnel.local_port
        );
        Ok(TunnelUpResult {
            lease_id,
            created: true,
            tunnel: st.info(&tunnel),
        })
    }

    fn reuse(
        &self,
        key: &str,
        p: &TunnelUpParams,
        owner: Option<OwnerId>,
    ) -> Option<TunnelUpResult> {
        let mut st = self.state.lock().unwrap();
        let t = st.tunnels.values().find(|t| t.matches(key, p)).cloned()?;
        let lease_id = st.add_lease(t.id, owner);
        debug!("lease {lease_id} reuses tunnel {}", t.id);
        Some(TunnelUpResult {
            lease_id,
            created: false,
            tunnel: st.info(&t),
        })
    }

    pub fn tunnel_release(self: &Arc<Self>, lease_id: u64) -> Result<ReleaseResult> {
        let mut st = self.state.lock().unwrap();
        let lease = st
            .leases
            .remove(&lease_id)
            .ok_or_else(|| Error::NotFound(format!("lease {lease_id}")))?;
        let closed = self.close_if_unleased(&mut st, lease.tunnel_id);
        Ok(ReleaseResult {
            tunnel_id: lease.tunnel_id,
            tunnel_closed: closed,
        })
    }

    /// Force-close a tunnel regardless of outstanding leases.
    pub fn tunnel_down(self: &Arc<Self>, id: u64) -> Result<TunnelInfo> {
        let mut st = self.state.lock().unwrap();
        let t = st
            .tunnels
            .get(&id)
            .cloned()
            .ok_or_else(|| Error::NotFound(format!("tunnel {id}")))?;
        let info = st.info(&t);
        st.leases.retain(|_, l| l.tunnel_id != id);
        self.close_if_unleased(&mut st, id);
        Ok(info)
    }

    /// Drop every connection-scoped lease held by `owner` (IPC disconnect).
    pub fn release_owner(self: &Arc<Self>, owner: OwnerId) {
        let mut st = self.state.lock().unwrap();
        let mut affected: Vec<u64> = Vec::new();
        st.leases.retain(|_, l| {
            if l.owner == Some(owner) {
                affected.push(l.tunnel_id);
                false
            } else {
                true
            }
        });
        affected.sort_unstable();
        affected.dedup();
        for id in affected {
            self.close_if_unleased(&mut st, id);
        }
    }

    fn close_if_unleased(self: &Arc<Self>, st: &mut State, tunnel_id: u64) -> bool {
        if st.lease_count(tunnel_id) > 0 {
            return false;
        }
        let Some(t) = st.tunnels.remove(&tunnel_id) else {
            return false;
        };
        t.stop();
        info!("tunnel {tunnel_id} closed");
        self.schedule_idle_gc();
        true
    }

    fn schedule_idle_gc(self: &Arc<Self>) {
        let engine = Arc::downgrade(self);
        let delay = self.config().idle_session_timeout;
        tokio::spawn(async move {
            tokio::time::sleep(delay).await;
            if let Some(engine) = engine.upgrade() {
                engine.gc_sessions().await;
            }
        });
    }

    /// Disconnect SSH sessions no tunnel uses any more.
    pub async fn gc_sessions(&self) {
        let in_use: Vec<String> = {
            let st = self.state.lock().unwrap();
            st.tunnels.values().map(|t| t.target.key()).collect()
        };
        self.pool.close_unused(&in_use).await;
    }

    pub fn tunnel_list(&self) -> Vec<TunnelInfo> {
        let st = self.state.lock().unwrap();
        let mut v: Vec<TunnelInfo> = st.tunnels.values().map(|t| st.info(t)).collect();
        v.sort_by_key(|t| t.id);
        v
    }

    pub async fn status(&self, socket: String) -> DaemonStatus {
        DaemonStatus {
            version: crate::VERSION.into(),
            build: crate::BUILD.into(),
            pid: std::process::id(),
            uptime_secs: self.started.elapsed().as_secs(),
            socket,
            sessions: self.pool.sessions().await,
            tunnels: self.state.lock().unwrap().tunnels.len(),
        }
    }

    pub async fn shutdown(&self) {
        let tunnels: Vec<Arc<Tunnel>> = {
            let mut st = self.state.lock().unwrap();
            st.leases.clear();
            st.tunnels.drain().map(|(_, t)| t).collect()
        };
        for t in tunnels {
            t.stop();
        }
        self.pool.close_all().await;
    }

    pub async fn shell_open(&self, p: ShellOpenParams) -> Result<ShellOpenResult> {
        let is_local = p.host.eq_ignore_ascii_case("local")
            || p.host.eq_ignore_ascii_case("localhost")
            || p.host == "127.0.0.1";
        if is_local {
            return self.shell_mgr.open_local(p).await;
        }
        let target = self.resolve_target(&p.host).await?;
        let opts = ConnectOptions {
            identity: p.identity.as_ref().map(Into::into),
            trust_host_key: p.trust_host_key.clone(),
            key_passphrase: p.key_passphrase.as_deref().map(SecretString::new),
        };
        self.shell_mgr.open(&self.pool, &target, &opts, p).await
    }

    /// Saved vault hosts, or empty when the vault is locked/uninitialised.
    pub fn vault_hosts(&self) -> Vec<crate::vault::VaultHost> {
        self.vault_mgr.list().map(|d| d.hosts).unwrap_or_default()
    }

    pub async fn diagnose_connect(
        &self,
        p: crate::diag::DiagnoseParams,
    ) -> crate::diag::DiagnoseReport {
        let hosts = self.vault_hosts();
        crate::diag::diagnose_connect(&self.pool, self.config(), &hosts, p).await
    }

    /// Standard `ssh-copy-id` flow: authenticates once using an ephemeral password
    /// (after enforcing host key verification / TOFU), installs a local public key
    /// into remote `~/.ssh/authorized_keys` with `0700`/`0600` permissions, and
    /// verifies key-based login. The password is never persisted or logged.
    pub async fn install_key(
        &self,
        p: crate::keymgr::KeyInstallParams,
    ) -> Result<crate::keymgr::KeyInstallResult> {
        let ssh_dir = crate::keymgr::default_ssh_dir();
        self.install_key_in_dir(p, &ssh_dir).await
    }

    pub async fn install_key_in_dir(
        &self,
        p: crate::keymgr::KeyInstallParams,
        ssh_dir: &std::path::Path,
    ) -> Result<crate::keymgr::KeyInstallResult> {
        let target = target::resolve(&p.host, self.config())?;
        let password = SecretString::new(p.password);

        // Pre-validate key selection before making a network connection.
        let existing_key = if p.force_generate {
            None
        } else {
            crate::keymgr::resolve_existing_key(p.key_name_or_path.as_deref(), Some(ssh_dir))?
        };
        if existing_key.is_none() && !p.generate_if_missing && !p.force_generate {
            return Err(Error::NotFound(
                "No local SSH key found in ~/.ssh; generate one or enable generate_if_missing"
                    .into(),
            ));
        }

        let opts = ConnectOptions {
            identity: None,
            trust_host_key: p.trust_host_key.clone(),
            key_passphrase: None,
        };

        // 1. Handshake (verifies host key / TOFU) + one-time password authentication.
        let pw_session = self
            .pool
            .open_password_session(&target, &opts, &password)
            .await?;

        // 2. Now that host key & password succeeded, prepare or generate the key pair.
        let (key_info, generated_new_key) = match existing_key {
            Some(k) => (k, false),
            None => {
                let name = crate::keymgr::choose_new_key_name(ssh_dir);
                let generated = crate::keymgr::generate_key_pair(crate::keymgr::KeyGenParams {
                    algorithm: Some("ed25519".into()),
                    name: Some(name),
                    comment: None,
                    passphrase: p.key_passphrase.clone(),
                    save_to_disk: true,
                    directory: Some(ssh_dir.to_string_lossy().to_string()),
                })?;
                (generated.key, true)
            }
        };

        // 3. Validate public key line and install on remote host.
        let (pub_line, key_blob) =
            crate::keymgr::validate_openssh_public_key(&key_info.public_key)?;
        let install_res = pw_session
            .install_authorized_key(&pub_line, &key_blob, Some(password.as_str()))
            .await;
        pw_session.disconnect().await;
        let already_installed = match install_res {
            Ok(v) => v,
            Err(e) => {
                // Reverse newly generated local key files if remote installation failed.
                if generated_new_key {
                    let _ = std::fs::remove_file(&key_info.path);
                    if let Some(ref pub_path) = key_info.pub_path {
                        let _ = std::fs::remove_file(pub_path);
                    }
                }
                return Err(e);
            }
        };

        // 4. Best-effort verification that key-based auth now works.
        let verify_opts = ConnectOptions {
            identity: Some(std::path::PathBuf::from(&key_info.path)),
            trust_host_key: None,
            key_passphrase: p.key_passphrase.map(SecretString::new),
        };
        let verified = self
            .pool
            .probe_login(&target, &verify_opts, &target.user)
            .await
            .is_ok();

        info!(
            "SSH key '{}' {} on {} (verified={})",
            key_info.name,
            if already_installed {
                "already present"
            } else {
                "installed"
            },
            crate::redact::redact_session_key(&target.key()),
            verified
        );

        Ok(crate::keymgr::KeyInstallResult {
            host: format!("{}:{}", target.host, target.port),
            user: target.user,
            key_name: key_info.name,
            key_path: key_info.path,
            pub_path: key_info.pub_path,
            fingerprint: key_info.fingerprint,
            generated_new_key,
            already_installed,
            verified,
        })
    }

    pub async fn shell_resize(&self, p: ShellResizeParams) -> Result<()> {
        self.shell_mgr.resize(p.shell_id, p.cols, p.rows).await
    }

    pub async fn shell_kill(&self, p: ShellKillParams) -> Result<()> {
        self.shell_mgr.kill(p.shell_id).await
    }

    pub async fn shell_list(&self) -> Vec<ShellInfo> {
        self.shell_mgr.list().await
    }

    pub async fn get_shell(&self, id: u64) -> Option<Arc<ShellSession>> {
        self.shell_mgr.get(id).await
    }

    pub async fn find_shell_by_host(&self, host: &str) -> Option<Arc<ShellSession>> {
        self.shell_mgr.find_by_host(host).await
    }

    pub async fn vault_apply_preset(
        self: &Arc<Self>,
        params: crate::protocol::VaultApplyPresetParams,
        owner: Option<OwnerId>,
    ) -> Result<Vec<TunnelUpResult>> {
        let vault = self.vault_mgr.list()?;
        let preset = vault
            .presets
            .iter()
            .find(|p| p.name == params.name)
            .ok_or_else(|| {
                Error::NotFound(format!("preset '{}' not found in vault", params.name))
            })?;

        // Check if target is a vaulted host
        let vaulted_host = vault.hosts.iter().find(|h| h.alias == preset.target);
        let (host_str, identity) = if let Some(h) = vaulted_host {
            let user_prefix = h
                .user
                .as_deref()
                .map(|u| format!("{u}@"))
                .unwrap_or_default();
            let dest = format!("{user_prefix}{}:{}", h.hostname, h.port);
            (dest, h.identity_file.clone())
        } else {
            (preset.target.clone(), None)
        };

        let mut results = Vec::new();
        for f in &preset.forwards {
            let up_params = TunnelUpParams {
                kind: f.kind,
                host: host_str.clone(),
                remote_host: f.remote_host.clone(),
                remote_port: f.remote_port,
                local_port: f.local_port,
                bind: f.bind.clone(),
                strict_port: false,
                persist: params.persist,
                identity: identity.clone(),
                trust_host_key: None,
                key_passphrase: None,
            };
            let res = self.tunnel_up(up_params, owner).await?;
            results.push(res);
        }
        Ok(results)
    }
}

async fn bind_listener(bind: &str, port: u16, strict: bool) -> Result<(TcpListener, bool)> {
    let addr = |p: u16| -> String {
        if bind.contains(':') && !bind.starts_with('[') {
            format!("[{bind}]:{p}")
        } else {
            format!("{bind}:{p}")
        }
    };
    match TcpListener::bind(addr(port)).await {
        Ok(l) => Ok((l, false)),
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && port != 0 => {
            if strict {
                return Err(Error::PortInUse { addr: addr(port) });
            }
            info!("{} busy, falling back to an ephemeral port", addr(port));
            Ok((TcpListener::bind(addr(0)).await?, true))
        }
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
            Err(Error::PortInUse { addr: addr(port) })
        }
        Err(e) => Err(Error::InvalidParams(format!(
            "cannot bind {}: {e}",
            addr(port)
        ))),
    }
}

async fn accept_loop(listener: TcpListener, tunnel: Arc<Tunnel>, pool: Arc<SessionPool>) {
    let mut conns = JoinSet::new();
    loop {
        while conns.try_join_next().is_some() {}
        let (sock, peer) = match listener.accept().await {
            Ok(x) => x,
            Err(e) => {
                warn!("tunnel {} accept error: {e}", tunnel.id);
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                continue;
            }
        };
        let _ = sock.set_nodelay(true);
        match tunnel.kind {
            TunnelKind::Local => {
                conns.spawn(forward_local(sock, peer, tunnel.clone(), pool.clone()));
            }
            TunnelKind::Dynamic => {
                conns.spawn(forward_socks5(sock, peer, tunnel.clone(), pool.clone()));
            }
            TunnelKind::Remote => unreachable!(),
        }
    }
}

async fn remote_accept_loop(mut rx: mpsc::UnboundedReceiver<Channel<Msg>>, tunnel: Arc<Tunnel>) {
    let mut conns = JoinSet::new();
    while let Some(ch) = rx.recv().await {
        while conns.try_join_next().is_some() {}
        conns.spawn(forward_remote(ch, tunnel.clone()));
    }
}

async fn forward_local(sock: TcpStream, peer: SocketAddr, t: Arc<Tunnel>, pool: Arc<SessionPool>) {
    t.stats.total.fetch_add(1, Ordering::Relaxed);
    let ch = match pool
        .open_direct_tcpip(&t.target, &t.opts, &t.remote_host, t.remote_port, peer)
        .await
    {
        Ok(ch) => ch,
        Err(e) => {
            t.stats.failed.fetch_add(1, Ordering::Relaxed);
            warn!("tunnel {}: {e}", t.id);
            *t.last_error.lock().unwrap() = Some(e.to_string());
            return;
        }
    };
    t.stats.active.fetch_add(1, Ordering::Relaxed);
    let (lr, lw) = sock.into_split();
    let (rr, rw) = tokio::io::split(ch.into_stream());
    let _ = tokio::join!(pump(lr, rw, &t.stats.up), pump(rr, lw, &t.stats.down));
    t.stats.active.fetch_sub(1, Ordering::Relaxed);
}

async fn forward_remote(ch: Channel<Msg>, t: Arc<Tunnel>) {
    t.stats.total.fetch_add(1, Ordering::Relaxed);
    let sock = match TcpStream::connect((t.bind.as_str(), t.local_port)).await {
        Ok(s) => s,
        Err(e) => {
            t.stats.failed.fetch_add(1, Ordering::Relaxed);
            warn!(
                "tunnel {} (-R) local connect {}:{} failed: {e}",
                t.id, t.bind, t.local_port
            );
            *t.last_error.lock().unwrap() = Some(e.to_string());
            return;
        }
    };
    let _ = sock.set_nodelay(true);
    t.stats.active.fetch_add(1, Ordering::Relaxed);
    let (lr, lw) = sock.into_split();
    let (rr, rw) = tokio::io::split(ch.into_stream());
    let _ = tokio::join!(pump(lr, rw, &t.stats.up), pump(rr, lw, &t.stats.down));
    t.stats.active.fetch_sub(1, Ordering::Relaxed);
}

/// Minimal RFC 1928 SOCKS5 `CONNECT` handler backed by SSH `direct-tcpip`.
async fn forward_socks5(
    mut sock: TcpStream,
    peer: SocketAddr,
    t: Arc<Tunnel>,
    pool: Arc<SessionPool>,
) {
    t.stats.total.fetch_add(1, Ordering::Relaxed);
    let (dst_host, dst_port) = match socks5_handshake(&mut sock).await {
        Ok(target) => target,
        Err(e) => {
            t.stats.failed.fetch_add(1, Ordering::Relaxed);
            debug!("tunnel {} socks5 handshake error: {e}", t.id);
            *t.last_error.lock().unwrap() = Some(format!("socks5: {e}"));
            return;
        }
    };
    let ch = match pool
        .open_direct_tcpip(&t.target, &t.opts, &dst_host, dst_port, peer)
        .await
    {
        Ok(ch) => ch,
        Err(e) => {
            let _ = sock
                .write_all(&[0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await;
            t.stats.failed.fetch_add(1, Ordering::Relaxed);
            warn!("tunnel {} socks5 -> {dst_host}:{dst_port}: {e}", t.id);
            *t.last_error.lock().unwrap() = Some(e.to_string());
            return;
        }
    };
    if sock
        .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        .await
        .is_err()
    {
        return;
    }
    t.stats.active.fetch_add(1, Ordering::Relaxed);
    let (lr, lw) = sock.into_split();
    let (rr, rw) = tokio::io::split(ch.into_stream());
    let _ = tokio::join!(pump(lr, rw, &t.stats.up), pump(rr, lw, &t.stats.down));
    t.stats.active.fetch_sub(1, Ordering::Relaxed);
}

async fn socks5_handshake(sock: &mut TcpStream) -> std::io::Result<(String, u16)> {
    use std::io::ErrorKind;
    let mut hdr = [0u8; 2];
    sock.read_exact(&mut hdr).await?;
    if hdr[0] != 0x05 {
        return Err(std::io::Error::new(ErrorKind::InvalidData, "not SOCKS5"));
    }
    let mut methods = vec![0u8; hdr[1] as usize];
    sock.read_exact(&mut methods).await?;
    if !methods.contains(&0x00) {
        let _ = sock.write_all(&[0x05, 0xFF]).await;
        return Err(std::io::Error::new(
            ErrorKind::PermissionDenied,
            "client does not accept no-auth",
        ));
    }
    sock.write_all(&[0x05, 0x00]).await?;

    let mut req = [0u8; 4];
    sock.read_exact(&mut req).await?;
    if req[0] != 0x05 {
        return Err(std::io::Error::new(
            ErrorKind::InvalidData,
            "bad SOCKS5 request",
        ));
    }
    if req[1] != 0x01 {
        let _ = sock
            .write_all(&[0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            .await;
        return Err(std::io::Error::new(
            ErrorKind::Unsupported,
            "only CONNECT (0x01) is supported",
        ));
    }
    let host = match req[3] {
        0x01 => {
            let mut b = [0u8; 4];
            sock.read_exact(&mut b).await?;
            Ipv4Addr::from(b).to_string()
        }
        0x03 => {
            let mut len = [0u8; 1];
            sock.read_exact(&mut len).await?;
            let mut domain = vec![0u8; len[0] as usize];
            sock.read_exact(&mut domain).await?;
            String::from_utf8(domain)
                .map_err(|_| std::io::Error::new(ErrorKind::InvalidData, "non-utf8 domain"))?
        }
        0x04 => {
            let mut b = [0u8; 16];
            sock.read_exact(&mut b).await?;
            Ipv6Addr::from(b).to_string()
        }
        _ => {
            let _ = sock
                .write_all(&[0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await;
            return Err(std::io::Error::new(ErrorKind::Unsupported, "bad ATYP"));
        }
    };
    let mut port_b = [0u8; 2];
    sock.read_exact(&mut port_b).await?;
    let port = u16::from_be_bytes(port_b);
    Ok((host, port))
}

/// Copy until EOF, counting bytes as they flow (live telemetry), then
/// propagate the half-close.
async fn pump<R, W>(mut r: R, mut w: W, counter: &AtomicU64) -> std::io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut buf = vec![0u8; 32 * 1024];
    let res = async {
        loop {
            let n = r.read(&mut buf).await?;
            if n == 0 {
                return Ok(());
            }
            w.write_all(&buf[..n]).await?;
            counter.fetch_add(n as u64, Ordering::Relaxed);
        }
    }
    .await;
    let _ = w.shutdown().await;
    res
}

#[cfg(test)]
mod socks5_tests {
    use super::*;

    /// Run `socks5_handshake` on the server end of a loopback TCP pair while
    /// the client end writes `client_bytes`. Returns the handshake result and
    /// every byte the server wrote back.
    async fn handshake(client_bytes: Vec<u8>) -> (std::io::Result<(String, u16)>, Vec<u8>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let client = tokio::spawn(async move {
            let mut c = TcpStream::connect(addr).await.unwrap();
            c.write_all(&client_bytes).await.unwrap();
            c.shutdown().await.unwrap();
            let mut reply = Vec::new();
            let _ = c.read_to_end(&mut reply).await;
            reply
        });
        let (mut server, _) = listener.accept().await.unwrap();
        let res = socks5_handshake(&mut server).await;
        // Drain unread request bytes before closing: closing a socket with
        // pending input sends RST, which could discard the reply in flight.
        let mut rest = Vec::new();
        let _ = server.read_to_end(&mut rest).await;
        drop(server);
        (res, client.await.unwrap())
    }

    #[tokio::test]
    async fn connect_ipv4() {
        let (res, reply) = handshake(vec![
            0x05, 0x01, 0x00, // greeting: 1 method, no-auth
            0x05, 0x01, 0x00, 0x01, 10, 0, 0, 7, 0x1F, 0x90, // CONNECT 10.0.0.7:8080
        ])
        .await;
        assert_eq!(res.unwrap(), ("10.0.0.7".to_string(), 8080));
        assert_eq!(reply, [0x05, 0x00]);
    }

    #[tokio::test]
    async fn connect_domain() {
        let mut req = vec![0x05, 0x02, 0x02, 0x00, 0x05, 0x01, 0x00, 0x03, 11];
        req.extend_from_slice(b"example.com");
        req.extend_from_slice(&443u16.to_be_bytes());
        let (res, reply) = handshake(req).await;
        assert_eq!(res.unwrap(), ("example.com".to_string(), 443));
        assert_eq!(reply, [0x05, 0x00]);
    }

    #[tokio::test]
    async fn connect_ipv6() {
        let mut req = vec![0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x04];
        req.extend_from_slice(&Ipv6Addr::LOCALHOST.octets());
        req.extend_from_slice(&22u16.to_be_bytes());
        let (res, _) = handshake(req).await;
        assert_eq!(res.unwrap(), ("::1".to_string(), 22));
    }

    #[tokio::test]
    async fn rejects_non_socks5_greeting() {
        let (res, reply) = handshake(vec![0x04, 0x01, 0x00]).await;
        assert_eq!(res.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
        assert!(reply.is_empty());
    }

    #[tokio::test]
    async fn rejects_clients_without_no_auth() {
        // Only username/password (0x02) offered.
        let (res, reply) = handshake(vec![0x05, 0x01, 0x02]).await;
        assert_eq!(
            res.unwrap_err().kind(),
            std::io::ErrorKind::PermissionDenied
        );
        assert_eq!(reply, [0x05, 0xFF]);
    }

    #[tokio::test]
    async fn rejects_bind_and_udp_commands() {
        for cmd in [0x02u8, 0x03] {
            let (res, reply) = handshake(vec![
                0x05, 0x01, 0x00, 0x05, cmd, 0x00, 0x01, 1, 2, 3, 4, 0, 80,
            ])
            .await;
            assert_eq!(res.unwrap_err().kind(), std::io::ErrorKind::Unsupported);
            // Method selection, then "command not supported" (0x07).
            assert_eq!(
                reply,
                [0x05, 0x00, 0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
            );
        }
    }

    #[tokio::test]
    async fn rejects_unknown_address_type() {
        let (res, reply) = handshake(vec![0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x09]).await;
        assert_eq!(res.unwrap_err().kind(), std::io::ErrorKind::Unsupported);
        assert_eq!(
            reply,
            [0x05, 0x00, 0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        );
    }

    #[tokio::test]
    async fn rejects_non_utf8_domain() {
        let req = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 2, 0xFF, 0xFE, 0, 80,
        ];
        let (res, _) = handshake(req).await;
        assert_eq!(res.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
    }

    #[tokio::test]
    async fn truncated_request_is_an_error() {
        // Greeting OK, then EOF before the port bytes.
        let (res, _) = handshake(vec![0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, 1, 2, 3, 4]).await;
        assert_eq!(res.unwrap_err().kind(), std::io::ErrorKind::UnexpectedEof);
    }

    #[tokio::test]
    async fn pump_copies_counts_and_half_closes() {
        let payload: Vec<u8> = (0..100_000u32).map(|i| i as u8).collect();
        let (mut src_w, src_r) = tokio::io::duplex(4096);
        let (dst_w, mut dst_r) = tokio::io::duplex(4096);
        let counter = AtomicU64::new(0);
        let data = payload.clone();
        let writer = async move {
            src_w.write_all(&data).await.unwrap();
            drop(src_w);
        };
        let reader = async move {
            let mut out = Vec::new();
            dst_r.read_to_end(&mut out).await.unwrap();
            out
        };
        let (res, (), out) = tokio::join!(pump(src_r, dst_w, &counter), writer, reader);
        res.unwrap();
        assert_eq!(out, payload, "data copied verbatim and EOF propagated");
        assert_eq!(counter.load(Ordering::Relaxed), payload.len() as u64);
    }
}

#[cfg(test)]
mod matching_tests {
    use super::*;

    fn target() -> ResolvedTarget {
        ResolvedTarget {
            alias: "h".into(),
            user: "u".into(),
            host: "h.example".into(),
            port: 22,
            identity_files: vec![],
            proxy_command: None,
            proxy_jump: None,
            known_hosts: std::path::PathBuf::from("/dev/null"),
            user_source: "test".into(),
            ssh: russh_config::Config::default("h.example"),
        }
    }

    fn tunnel(kind: TunnelKind, remote_port: u16, local_port: u16, requested: u16) -> Tunnel {
        Tunnel {
            id: 1,
            kind,
            target: target(),
            opts: ConnectOptions::default(),
            remote_host: "localhost".into(),
            remote_port,
            bind: "127.0.0.1".into(),
            local_port,
            requested_port: requested,
            port_reassigned: false,
            created_at: 0,
            stats: Stats::default(),
            last_error: Mutex::new(None),
            accept_task: Mutex::new(None),
            remote_session: Mutex::new(None),
        }
    }

    fn params(kind: TunnelKind, remote_port: u16, local_port: Option<u16>) -> TunnelUpParams {
        serde_json::from_value(serde_json::json!({
            "kind": kind,
            "host": "h",
            "remote_port": remote_port,
            "local_port": local_port,
        }))
        .unwrap()
    }

    #[test]
    fn local_matches_same_destination_and_any_port() {
        let t = tunnel(TunnelKind::Local, 80, 5000, 0);
        let key = t.target.key();
        assert!(t.matches(&key, &params(TunnelKind::Local, 80, None)));
        assert!(t.matches(&key, &params(TunnelKind::Local, 80, Some(0))));
        assert!(t.matches(&key, &params(TunnelKind::Local, 80, Some(5000))));
        assert!(!t.matches(&key, &params(TunnelKind::Local, 81, None)));
        assert!(!t.matches(&key, &params(TunnelKind::Local, 80, Some(5001))));
    }

    #[test]
    fn rejects_other_kind_target_or_bind() {
        let t = tunnel(TunnelKind::Local, 80, 5000, 0);
        let key = t.target.key();
        assert!(!t.matches(&key, &params(TunnelKind::Dynamic, 80, None)));
        assert!(!t.matches("other@host:22", &params(TunnelKind::Local, 80, None)));
        let mut p = params(TunnelKind::Local, 80, None);
        p.bind = "0.0.0.0".into();
        assert!(!t.matches(&key, &p));
    }

    #[test]
    fn requested_port_matches_unless_strict() {
        // Asked for 6000, got 5000 (fallback).
        let t = tunnel(TunnelKind::Local, 80, 5000, 6000);
        let key = t.target.key();
        assert!(t.matches(&key, &params(TunnelKind::Local, 80, Some(6000))));
        let mut p = params(TunnelKind::Local, 80, Some(6000));
        p.strict_port = true;
        assert!(!t.matches(&key, &p));
    }

    #[test]
    fn dynamic_ignores_remote_fields() {
        let t = tunnel(TunnelKind::Dynamic, 0, 1080, 0);
        let key = t.target.key();
        assert!(t.matches(&key, &params(TunnelKind::Dynamic, 99, None)));
        assert!(t.matches(&key, &params(TunnelKind::Dynamic, 0, Some(1080))));
        assert!(!t.matches(&key, &params(TunnelKind::Dynamic, 0, Some(1081))));
    }

    #[test]
    fn remote_requires_local_port_and_allows_wildcard_remote_port() {
        let t = tunnel(TunnelKind::Remote, 8080, 3000, 0);
        let key = t.target.key();
        assert!(t.matches(&key, &params(TunnelKind::Remote, 8080, Some(3000))));
        assert!(t.matches(&key, &params(TunnelKind::Remote, 0, Some(3000))));
        assert!(!t.matches(&key, &params(TunnelKind::Remote, 8081, Some(3000))));
        assert!(!t.matches(&key, &params(TunnelKind::Remote, 8080, None)));
        assert!(!t.matches(&key, &params(TunnelKind::Remote, 8080, Some(3001))));
    }

    #[test]
    fn lease_bookkeeping_and_info_counts() {
        let mut st = State::default();
        let t = tunnel(TunnelKind::Local, 80, 5000, 0);
        let a = st.add_lease(t.id, Some(7));
        let b = st.add_lease(t.id, None);
        st.add_lease(99, None);
        assert_ne!(a, b);
        assert_eq!(st.lease_count(t.id), 2);
        assert_eq!(st.lease_count(99), 1);
        assert_eq!(st.lease_count(42), 0);
        let info = st.info(&t);
        assert_eq!(info.leases, 2);
        assert_eq!(info.persistent_leases, 1);
        assert_eq!(info.local_port, 5000);
    }
}
