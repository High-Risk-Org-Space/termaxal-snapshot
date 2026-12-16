//! SSH connection establishment, host-key policy, authentication and the
//! per-destination session pool.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};

use russh::client::{self, ChannelOpenHandle, Handle, Msg};
use russh::keys::{
    self, HashAlg, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate, agent::AgentIdentity,
};
use russh::{Channel, ChannelOpenFailure, Disconnect};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Mutex as AsyncMutex, mpsc};
use tracing::{debug, info, warn};

use crate::protocol::SessionInfo;
use crate::target::{self, EngineConfig, ResolvedTarget};
use crate::{Error, Result, now_unix};

/// Ephemeral in-memory secret (e.g. SSH key passphrase) that is never printed
/// in `Debug` output and is zeroized on `Drop`. Never persisted to disk.
#[derive(Clone, Default)]
pub struct SecretString(String);

impl SecretString {
    pub fn new(s: impl Into<String>) -> Self {
        Self(s.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for SecretString {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("<redacted>")
    }
}

impl Drop for SecretString {
    fn drop(&mut self) {
        // SAFETY: overwriting the owned String's backing buffer with zeroes
        // before deallocation preserves valid UTF-8 (all NUL bytes).
        unsafe {
            let bytes = self.0.as_bytes_mut();
            for b in bytes.iter_mut() {
                std::ptr::write_volatile(b, 0);
            }
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }
}

/// Per-attempt connection options supplied by the requesting frontend.
#[derive(Debug, Clone, Default)]
pub struct ConnectOptions {
    pub identity: Option<PathBuf>,
    /// Fingerprint (`SHA256:...`) the user approved for an unknown host key.
    pub trust_host_key: Option<String>,
    /// Ephemeral passphrase for decrypting an encrypted SSH private key in
    /// memory for this connection attempt only. Never logged or stored.
    pub key_passphrase: Option<SecretString>,
}

trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}

type RemoteForwards = Arc<StdMutex<HashMap<u16, mpsc::UnboundedSender<Channel<Msg>>>>>;

pub(crate) struct ClientHandler {
    host: String,
    port: u16,
    known_hosts: PathBuf,
    trust: Option<String>,
    /// Why the host key was rejected, surfaced instead of russh's generic error.
    rejection: Arc<StdMutex<Option<Error>>>,
    remote_forwards: RemoteForwards,
    channels_opened: Arc<AtomicU64>,
}

fn host_public_key(key: &PublicKeyOrCertificate) -> PublicKey {
    match key {
        PublicKeyOrCertificate::PublicKey { key, .. } => key.clone(),
        // Host certificates: pin the underlying key like OpenSSH does without
        // a @cert-authority line.
        PublicKeyOrCertificate::Certificate(c) => PublicKey::new(c.public_key().clone(), ""),
    }
}

pub fn fingerprint(key: &PublicKey) -> String {
    key.fingerprint(HashAlg::Sha256).to_string()
}

impl client::Handler for ClientHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let key = host_public_key(server_key);
        let fp = fingerprint(&key);
        let reject = |e: Error| {
            *self.rejection.lock().unwrap() = Some(e);
            Ok(false)
        };
        match keys::check_known_hosts_path(&self.host, self.port, &key, &self.known_hosts) {
            Ok(true) => Ok(true),
            Ok(false) if self.trust.as_deref() == Some(fp.as_str()) => {
                if let Some(dir) = self.known_hosts.parent() {
                    create_private_dir(dir);
                }
                if let Err(e) = keys::known_hosts::learn_known_hosts_path(
                    &self.host,
                    self.port,
                    &key,
                    &self.known_hosts,
                ) {
                    warn!(
                        "could not record host key in {}: {e}",
                        crate::redact::redact_path(&self.known_hosts)
                    );
                }
                info!(
                    "trusted new host key for {}",
                    crate::redact::redact_host_port(&self.host, self.port)
                );
                Ok(true)
            }
            Ok(false) => reject(Error::HostKeyUnknown {
                host: self.host.clone(),
                port: self.port,
                algorithm: key.algorithm().to_string(),
                fingerprint: fp,
            }),
            Err(keys::Error::KeyChanged { line }) => reject(Error::HostKeyChanged {
                host: self.host.clone(),
                port: self.port,
                fingerprint: fp,
                known_hosts: self.known_hosts.display().to_string(),
                line,
            }),
            Err(e) => reject(Error::Other(format!(
                "cannot read {}: {e}",
                self.known_hosts.display()
            ))),
        }
    }

    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: Channel<Msg>,
        _connected_address: &str,
        connected_port: u32,
        _originator_address: &str,
        _originator_port: u32,
        reply: ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        let tx = self
            .remote_forwards
            .lock()
            .unwrap()
            .get(&(connected_port as u16))
            .cloned();
        match tx {
            Some(tx) if tx.send(channel).is_ok() => {
                self.channels_opened.fetch_add(1, Ordering::Relaxed);
                reply.accept().await;
            }
            _ => {
                reply
                    .reject(ChannelOpenFailure::AdministrativelyProhibited)
                    .await;
            }
        }
        Ok(())
    }
}

fn create_private_dir(dir: &Path) {
    if dir.exists() {
        return;
    }
    let _ = std::fs::create_dir_all(dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
}

/// A live, authenticated SSH connection shared by every tunnel to that host.
pub struct Session {
    pub key: String,
    handle: Handle<ClientHandler>,
    connected_at: u64,
    channels_opened: Arc<AtomicU64>,
    remote_forwards: RemoteForwards,
    sftp: AsyncMutex<Option<Arc<russh_sftp::client::SftpSession>>>,
    /// Jump-host session this connection is tunnelled through (kept alive).
    via: Option<Arc<Session>>,
}

impl Session {
    pub fn is_closed(&self) -> bool {
        self.handle.is_closed()
    }

    pub async fn open_direct_tcpip(
        &self,
        host: &str,
        port: u16,
        originator: std::net::SocketAddr,
    ) -> Result<Channel<Msg>> {
        let ch = self
            .handle
            .channel_open_direct_tcpip(
                host,
                port as u32,
                originator.ip().to_string(),
                originator.port() as u32,
            )
            .await
            .map_err(|e| Error::ChannelFailed {
                target: format!("{host}:{port}"),
                reason: e.to_string(),
            })?;
        self.channels_opened.fetch_add(1, Ordering::Relaxed);
        Ok(ch)
    }

    /// Ask the SSH server to listen on `bind_addr:remote_port` (`-R`) and
    /// route accepted channels to the returned receiver.
    pub async fn start_remote_forward(
        &self,
        bind_addr: &str,
        remote_port: u16,
    ) -> Result<(u16, mpsc::UnboundedReceiver<Channel<Msg>>)> {
        if remote_port != 0
            && self
                .remote_forwards
                .lock()
                .unwrap()
                .contains_key(&remote_port)
        {
            return Err(Error::PortInUse {
                addr: format!("{bind_addr}:{remote_port} (remote)"),
            });
        }
        let allocated = self
            .handle
            .tcpip_forward(bind_addr, remote_port as u32)
            .await
            .map_err(|e| Error::ChannelFailed {
                target: format!("{bind_addr}:{remote_port} (remote)"),
                reason: e.to_string(),
            })?;
        let actual_port = if allocated != 0 {
            allocated as u16
        } else {
            remote_port
        };
        let (tx, rx) = mpsc::unbounded_channel();
        self.remote_forwards.lock().unwrap().insert(actual_port, tx);
        Ok((actual_port, rx))
    }

    pub async fn stop_remote_forward(&self, bind_addr: &str, remote_port: u16) {
        self.remote_forwards.lock().unwrap().remove(&remote_port);
        let _ = self
            .handle
            .cancel_tcpip_forward(bind_addr, remote_port as u32)
            .await;
    }

    pub async fn channel_open_session(&self) -> Result<russh::Channel<russh::client::Msg>> {
        let channel =
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: self.key.clone(),
                    reason: format!("failed to open channel: {e}"),
                })?;
        self.channels_opened.fetch_add(1, Ordering::Relaxed);
        Ok(channel)
    }

    pub async fn sftp(&self) -> Result<Arc<russh_sftp::client::SftpSession>> {
        let mut guard = self.sftp.lock().await;
        if let Some(s) = guard.as_ref() {
            return Ok(s.clone());
        }
        let channel =
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: self.key.clone(),
                    reason: format!("failed to open channel for sftp: {e}"),
                })?;
        channel
            .request_subsystem(true, "sftp")
            .await
            .map_err(|e| Error::ChannelFailed {
                target: self.key.clone(),
                reason: format!("failed to request sftp subsystem: {e}"),
            })?;
        self.channels_opened.fetch_add(1, Ordering::Relaxed);
        let session = russh_sftp::client::SftpSession::new(channel.into_stream())
            .await
            .map_err(|e| Error::Other(format!("sftp session init failed: {e}")))?;
        let session = Arc::new(session);
        *guard = Some(session.clone());
        Ok(session)
    }

    pub async fn disconnect(&self) {
        let _ = self
            .handle
            .disconnect(Disconnect::ByApplication, "", "en")
            .await;
    }

    pub fn info(&self) -> SessionInfo {
        SessionInfo {
            host: self.key.clone(),
            connected: !self.is_closed(),
            channels_opened: self.channels_opened.load(Ordering::Relaxed),
            connected_at: self.connected_at,
        }
    }
}

type Slot = Arc<AsyncMutex<Option<Arc<Session>>>>;

/// One SSH connection per destination, created lazily, re-established
/// transparently when the previous one died.
pub struct SessionPool {
    cfg: Arc<EngineConfig>,
    slots: StdMutex<HashMap<String, Slot>>,
}

const MAX_JUMPS: usize = 8;

impl SessionPool {
    pub fn new(cfg: Arc<EngineConfig>) -> Self {
        Self {
            cfg,
            slots: StdMutex::new(HashMap::new()),
        }
    }

    pub fn config(&self) -> &EngineConfig {
        &self.cfg
    }

    fn slot(&self, key: &str) -> Slot {
        self.slots
            .lock()
            .unwrap()
            .entry(key.to_string())
            .or_default()
            .clone()
    }

    /// Return a live session, connecting (once, even under concurrent
    /// callers) if needed.
    pub async fn get(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
    ) -> Result<Arc<Session>> {
        self.get_depth(target, opts, 0).await
    }

    fn get_depth<'a>(
        &'a self,
        target: &'a ResolvedTarget,
        opts: &'a ConnectOptions,
        depth: usize,
    ) -> Pin<Box<dyn Future<Output = Result<Arc<Session>>> + Send + 'a>> {
        Box::pin(async move {
            let key = target.key();
            let slot = self.slot(&key);
            let mut guard = slot.lock().await;
            if let Some(s) = guard.as_ref() {
                if !s.is_closed() {
                    return Ok(s.clone());
                }
                info!(
                    "session {} dropped; reconnecting",
                    crate::redact::redact_session_key(&key)
                );
            }
            let fut = self.connect(target, opts, depth);
            let session = tokio::time::timeout(self.cfg.connect_timeout, fut)
                .await
                .map_err(|_| Error::ConnectFailed {
                    target: target.display(),
                    reason: format!("timed out after {:?}", self.cfg.connect_timeout),
                })??;
            let session = Arc::new(session);
            *guard = Some(session.clone());
            Ok(session)
        })
    }

    /// Transport + SSH handshake + host key verification (no authentication yet).
    async fn handshake(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        depth: usize,
    ) -> Result<(
        Handle<ClientHandler>,
        Option<Arc<Session>>,
        RemoteForwards,
        Arc<AtomicU64>,
    )> {
        let (stream, via) = self.transport(target, opts, depth).await?;
        let rejection = Arc::new(StdMutex::new(None));
        let remote_forwards: RemoteForwards = Arc::new(StdMutex::new(HashMap::new()));
        let channels_opened = Arc::new(AtomicU64::new(0));
        let handler = ClientHandler {
            host: target.host.clone(),
            port: target.port,
            known_hosts: target.known_hosts.clone(),
            trust: opts.trust_host_key.clone(),
            rejection: rejection.clone(),
            remote_forwards: remote_forwards.clone(),
            channels_opened: channels_opened.clone(),
        };
        let config = Arc::new(client::Config {
            nodelay: true,
            keepalive_interval: Some(self.cfg.keepalive_interval),
            keepalive_max: 3,
            inactivity_timeout: None,
            ..Default::default()
        });
        let handle = match client::connect_stream(config, stream, handler).await {
            Ok(h) => h,
            Err(e) => {
                if let Some(why) = rejection.lock().unwrap().take() {
                    return Err(why);
                }
                return Err(Error::ConnectFailed {
                    target: target.display(),
                    reason: e.to_string(),
                });
            }
        };
        Ok((handle, via, remote_forwards, channels_opened))
    }

    async fn connect(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        depth: usize,
    ) -> Result<Session> {
        let (mut handle, via, remote_forwards, channels_opened) =
            self.handshake(target, opts, depth).await?;
        authenticate(&mut handle, target, opts, &self.cfg).await?;
        info!(
            "connected {}",
            crate::redact::redact_session_key(&target.key())
        );
        Ok(Session {
            key: target.key(),
            handle,
            connected_at: now_unix(),
            channels_opened,
            remote_forwards,
            sftp: AsyncMutex::new(None),
            via,
        })
    }

    /// Diagnostics: perform a throwaway handshake + authentication as `user`
    /// without caching a session. `Ok(Some(key))` means a login would succeed
    /// (key identifies what was accepted); `Err(AuthFailed{..})` carries the
    /// server's accepted methods and what was tried.
    pub async fn probe_login(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        user: &str,
    ) -> Result<String> {
        let mut t = target.clone();
        t.user = user.to_string();
        let (mut handle, _via, _rf, _co) = self.handshake(&t, opts, 0).await?;
        let r = authenticate(&mut handle, &t, opts, &self.cfg).await;
        let _ = handle
            .disconnect(Disconnect::ByApplication, "diagnostic probe", "en")
            .await;
        r
    }

    /// Perform a throwaway handshake (enforcing host key verification / TOFU first)
    /// and authenticate with an ephemeral one-time password (supporting both
    /// `password` and `keyboard-interactive`). Never caches the session or password.
    pub async fn open_password_session(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        password: &SecretString,
    ) -> Result<PasswordSession> {
        let fut = async {
            let (mut handle, _via, _rf, _co) = self.handshake(target, opts, 0).await?;
            authenticate_with_password(&mut handle, target, password).await?;
            Ok::<PasswordSession, Error>(PasswordSession {
                target_display: target.display(),
                handle,
                _via,
            })
        };
        tokio::time::timeout(self.cfg.connect_timeout, fut)
            .await
            .map_err(|_| Error::ConnectFailed {
                target: target.display(),
                reason: format!("timed out after {:?}", self.cfg.connect_timeout),
            })?
    }

    /// Byte stream to the SSH server: ProxyJump > ProxyCommand > TCP.
    async fn transport(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        depth: usize,
    ) -> Result<(Box<dyn Io>, Option<Arc<Session>>)> {
        if let Some(chain) = &target.proxy_jump {
            if depth >= MAX_JUMPS {
                return Err(Error::InvalidParams("ProxyJump chain too deep".into()));
            }
            // "a,b" means: reach b via a, then target via b.
            let mut hops: Vec<&str> = chain.split(',').map(str::trim).collect();
            let last = hops.pop().unwrap_or_default();
            let mut jump = target::resolve(last, &self.cfg)?;
            jump.proxy_jump = if hops.is_empty() {
                None
            } else {
                Some(hops.join(","))
            };
            // Jump hosts use agent/config keys; the explicit identity and the
            // trusted fingerprint apply along the whole route.
            let jump_session = self.get_depth(&jump, opts, depth + 1).await?;
            let origin = "127.0.0.1:0".parse().unwrap();
            let ch = jump_session
                .open_direct_tcpip(&target.host, target.port, origin)
                .await?;
            debug!(
                "jumped to {} via {}",
                crate::redact::redact_session_key(&target.display()),
                crate::redact::redact_session_key(&jump.key())
            );
            return Ok((Box::new(ch.into_stream()), Some(jump_session)));
        }
        // Fail fast with a clear VPN notification if the target IP/hostname
        // belongs to a VPN overlay that is not currently connected.
        let interfaces = crate::probe::detect_interfaces();
        if let Some(mismatch) = crate::probe::check_vpn_for_target(
            &target.host,
            target.host.parse().ok(),
            &[],
            &interfaces,
        ) {
            return Err(Error::VpnDisconnected {
                vpn_kind: mismatch.vpn_kind,
                vpn_name: mismatch.vpn_name,
                target: mismatch.target,
                reason: mismatch.reason,
                hint: mismatch.hint,
            });
        }
        let stream = target
            .ssh
            .stream()
            .await
            .map_err(|e| Error::ConnectFailed {
                target: target.display(),
                reason: match e {
                    russh_config::Error::Io(io) => io.to_string(),
                    other => other.to_string(),
                },
            })?;
        Ok((Box::new(stream), None))
    }

    /// Open a direct-tcpip channel, reconnecting once if the cached session
    /// turned out to be dead.
    pub async fn open_direct_tcpip(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        host: &str,
        port: u16,
        originator: std::net::SocketAddr,
    ) -> Result<Channel<Msg>> {
        let session = self.get(target, opts).await?;
        match session.open_direct_tcpip(host, port, originator).await {
            Err(e) if session.is_closed() => {
                debug!("channel open failed on dead session ({e}); retrying");
                let session = self.get(target, opts).await?;
                session.open_direct_tcpip(host, port, originator).await
            }
            r => r,
        }
    }

    pub async fn sftp(
        &self,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
    ) -> Result<Arc<russh_sftp::client::SftpSession>> {
        let session = self.get(target, opts).await?;
        match session.sftp().await {
            Err(e) if session.is_closed() => {
                debug!("sftp failed on dead session ({e}); retrying");
                let session = self.get(target, opts).await?;
                session.sftp().await
            }
            r => r,
        }
    }

    pub async fn sessions(&self) -> Vec<SessionInfo> {
        let slots: Vec<Slot> = self.slots.lock().unwrap().values().cloned().collect();
        let mut out = Vec::new();
        for slot in slots {
            if let Ok(g) = slot.try_lock()
                && let Some(s) = g.as_ref()
            {
                out.push(s.info());
            }
        }
        out.sort_by(|a, b| a.host.cmp(&b.host));
        out
    }

    /// Disconnect sessions that are neither in `in_use` nor a jump host of
    /// one that is. Sessions mid-handshake are left alone.
    pub async fn close_unused(&self, in_use: &[String]) {
        let snapshot: Vec<(String, Slot)> = self
            .slots
            .lock()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let mut keep: HashSet<String> = in_use.iter().cloned().collect();
        for (key, slot) in &snapshot {
            if !keep.contains(key) {
                continue;
            }
            if let Ok(g) = slot.try_lock() {
                let mut cur = g.as_ref().and_then(|s| s.via.clone());
                while let Some(parent) = cur {
                    keep.insert(parent.key.clone());
                    cur = parent.via.clone();
                }
            }
        }
        for (key, slot) in snapshot {
            if keep.contains(&key) {
                continue;
            }
            let Ok(mut g) = slot.try_lock() else { continue };
            if let Some(s) = g.take() {
                info!(
                    "closing idle session {}",
                    crate::redact::redact_session_key(&key)
                );
                s.disconnect().await;
            }
            drop(g);
            self.slots.lock().unwrap().remove(&key);
        }
    }

    pub async fn close_all(&self) {
        self.close_unused(&[]).await;
    }
}

async fn authenticate(
    handle: &mut Handle<ClientHandler>,
    target: &ResolvedTarget,
    opts: &ConnectOptions,
    cfg: &EngineConfig,
) -> Result<String> {
    let user = target.user.clone();
    let mut tried: Vec<String> = Vec::new();
    let rsa_hash = handle.best_supported_rsa_hash().await?.flatten();
    let passphrase = opts.key_passphrase.as_ref().map(SecretString::as_str);
    let mut encrypted_key: Option<PathBuf> = None;
    let mut wrong_passphrase_key: Option<PathBuf> = None;

    let try_file = async |handle: &mut Handle<ClientHandler>,
                          path: &Path,
                          tried: &mut Vec<String>,
                          encrypted_key: &mut Option<PathBuf>,
                          wrong_passphrase_key: &mut Option<PathBuf>|
           -> Result<bool> {
        if !path.is_file() {
            return Ok(false);
        }
        let display_path = crate::redact::redact_path(path);
        match keys::load_secret_key(path, passphrase) {
            Ok(k) => {
                tried.push(format!("key:{display_path}"));
                let r = handle
                    .authenticate_publickey(
                        &user,
                        PrivateKeyWithHashAlg::new(Arc::new(k), rsa_hash),
                    )
                    .await?;
                Ok(r.success())
            }
            Err(keys::Error::KeyIsEncrypted) => {
                encrypted_key.get_or_insert_with(|| path.to_path_buf());
                tried.push(format!("key:{display_path} (passphrase-protected)"));
                Ok(false)
            }
            Err(e) => {
                if passphrase.is_some()
                    && matches!(
                        keys::load_secret_key(path, None),
                        Err(keys::Error::KeyIsEncrypted)
                    )
                {
                    wrong_passphrase_key.get_or_insert_with(|| path.to_path_buf());
                    tried.push(format!("key:{display_path} (incorrect passphrase)"));
                } else {
                    tried.push(format!("key:{display_path} unusable ({e})"));
                }
                Ok(false)
            }
        }
    };

    if let Some(id) = &opts.identity
        && try_file(
            handle,
            &target::expand_tilde(id),
            &mut tried,
            &mut encrypted_key,
            &mut wrong_passphrase_key,
        )
        .await?
    {
        return Ok(tried.last().cloned().unwrap_or_default());
    }

    if cfg.use_agent && agent_configured() {
        match agent_auth(handle, &user, rsa_hash, &mut tried).await {
            Ok(true) => return Ok(tried.last().cloned().unwrap_or_default()),
            Ok(false) => {}
            Err(e) => tried.push(format!("agent unavailable ({e})")),
        }
    }

    let mut files = target.identity_files.clone();
    if files.is_empty()
        && cfg.default_identities
        && let Some(home) = target::home_dir()
    {
        for name in ["id_ed25519", "id_ecdsa", "id_rsa"] {
            files.push(home.join(".ssh").join(name));
        }
    }
    for f in files {
        if try_file(
            handle,
            &f,
            &mut tried,
            &mut encrypted_key,
            &mut wrong_passphrase_key,
        )
        .await?
        {
            return Ok(tried.last().cloned().unwrap_or_default());
        }
    }

    if tried.is_empty() {
        tried.push(
            "nothing: no usable identity (no agent keys, no IdentityFile, no ~/.ssh/id_*)".into(),
        );
    }
    // Ask the server which methods it would accept for this user.
    let methods: Vec<String> = match handle.authenticate_none(&user).await {
        Ok(russh::client::AuthResult::Failure {
            remaining_methods, ..
        }) => remaining_methods
            .iter()
            .map(|m| format!("{m:?}").to_lowercase())
            .collect(),
        Ok(_) => vec!["none".to_string()],
        Err(_) => Vec::new(),
    };
    let allows_pubkey = methods.is_empty()
        || methods
            .iter()
            .any(|m| m.contains("publickey") || m.contains("public"));
    if allows_pubkey {
        if let Some(path) = wrong_passphrase_key {
            return Err(Error::PassphraseRequired {
                key_path: crate::redact::redact_path(&path),
                host: format!("{}:{}", target.host, target.port),
                wrong_passphrase: true,
            });
        }
        if let Some(path) = encrypted_key {
            return Err(Error::PassphraseRequired {
                key_path: crate::redact::redact_path(&path),
                host: format!("{}:{}", target.host, target.port),
                wrong_passphrase: false,
            });
        }
    }
    Err(Error::AuthFailed {
        user,
        host: format!("{}:{}", target.host, target.port),
        tried,
        user_source: target.user_source.clone(),
        methods,
    })
}

/// Agent connection boxed behind one type: a Unix socket, a Windows named
/// pipe, or Pageant all speak the same agent protocol.
type DynAgent = keys::agent::client::AgentClient<
    Box<dyn keys::agent::client::AgentStream + Send + Unpin + 'static>,
>;

/// Whether an agent is worth trying at all. Unix agents are announced through
/// `SSH_AUTH_SOCK`; on Windows the OpenSSH agent and Pageant sit at well-known
/// locations, so always probe.
pub(crate) fn agent_configured() -> bool {
    cfg!(windows) || std::env::var_os("SSH_AUTH_SOCK").is_some()
}

#[cfg(unix)]
async fn connect_agent_with_identities()
-> std::result::Result<(DynAgent, Vec<AgentIdentity>), String> {
    let mut agent = keys::agent::client::AgentClient::connect_env()
        .await
        .map(|a| a.dynamic())
        .map_err(|e| format!("cannot connect to ssh-agent: {e}"))?;
    let ids = agent
        .request_identities()
        .await
        .map_err(|e| format!("ssh-agent refused identity listing: {e}"))?;
    Ok((agent, ids))
}

/// Windows agent discovery, in order:
/// 1. `SSH_AUTH_SOCK` naming a pipe (set by some agents, e.g. 1Password, or
///    by users pointing at a custom pipe);
/// 2. the built-in Windows OpenSSH agent service (`ssh-agent`), the same one
///    PowerShell's `ssh-add` talks to: `\\.\pipe\openssh-ssh-agent`;
/// 3. Pageant (PuTTY), via its named pipe or the legacy window-message transport.
///
/// Each candidate is verified with `request_identities()` before returning so a
/// broken/unresponsive pipe falls through to the next agent instead of failing
/// immediately.
#[cfg(windows)]
async fn connect_agent_with_identities()
-> std::result::Result<(DynAgent, Vec<AgentIdentity>), String> {
    use keys::agent::client::AgentClient;
    const OPENSSH_PIPE: &str = r"\\.\pipe\openssh-ssh-agent";
    let budget = std::time::Duration::from_secs(2);
    let mut errors = Vec::new();

    let mut pipes = Vec::new();
    if let Ok(p) = std::env::var("SSH_AUTH_SOCK")
        && p.starts_with(r"\\")
    {
        pipes.push(p);
    }
    if !pipes.iter().any(|p| p.eq_ignore_ascii_case(OPENSSH_PIPE)) {
        pipes.push(OPENSSH_PIPE.to_string());
    }

    for pipe in pipes {
        match tokio::time::timeout(budget, AgentClient::connect_named_pipe(&pipe)).await {
            Ok(Ok(a)) => {
                let mut agent = a.dynamic();
                match tokio::time::timeout(budget, agent.request_identities()).await {
                    Ok(Ok(ids)) => return Ok((agent, ids)),
                    Ok(Err(e)) => errors.push(format!("{pipe}: identity listing failed ({e})")),
                    Err(_) => errors.push(format!("{pipe}: identity listing timed out")),
                }
            }
            Ok(Err(e)) => errors.push(format!("{pipe}: {e}")),
            Err(_) => errors.push(format!("{pipe}: timed out")),
        }
    }
    match tokio::time::timeout(budget, AgentClient::connect_pageant()).await {
        Ok(Ok(a)) => {
            let mut agent = a.dynamic();
            match tokio::time::timeout(budget, agent.request_identities()).await {
                Ok(Ok(ids)) => return Ok((agent, ids)),
                Ok(Err(e)) => errors.push(format!("pageant: identity listing failed ({e})")),
                Err(_) => errors.push("pageant: identity listing timed out".into()),
            }
        }
        Ok(Err(e)) => errors.push(format!("pageant: {e}")),
        Err(_) => errors.push("pageant: timed out".into()),
    }
    Err(format!("no SSH agent reachable ({})", errors.join("; ")))
}

#[cfg(not(any(unix, windows)))]
async fn connect_agent_with_identities()
-> std::result::Result<(DynAgent, Vec<AgentIdentity>), String> {
    Err("ssh-agent is not supported on this platform".into())
}

async fn agent_auth(
    handle: &mut Handle<ClientHandler>,
    user: &str,
    rsa_hash: Option<HashAlg>,
    tried: &mut Vec<String>,
) -> Result<bool> {
    let (mut agent, ids) = connect_agent_with_identities()
        .await
        .map_err(Error::Other)?;
    for id in ids {
        let comment = match &id {
            AgentIdentity::PublicKey { comment, .. } => comment.clone(),
            AgentIdentity::Certificate { comment, .. } => comment.clone(),
        };
        tried.push(format!("agent:{comment}"));
        let pk = id.public_key().into_owned();
        match handle
            .authenticate_publickey_with(user, pk, rsa_hash, &mut agent)
            .await
        {
            Ok(r) if r.success() => return Ok(true),
            Ok(_) => {}
            Err(e) => debug!("agent signing failed: {e:?}"),
        }
    }
    Ok(false)
}

/// Comments/labels of keys currently held by the SSH agent (diagnostics).
pub async fn agent_identities() -> std::result::Result<Vec<String>, String> {
    let (_agent, ids) = connect_agent_with_identities().await?;
    Ok(ids
        .iter()
        .map(|id| match id {
            AgentIdentity::PublicKey { comment, .. } => comment.clone(),
            AgentIdentity::Certificate { comment, .. } => comment.clone(),
        })
        .collect())
}

/// Throwaway SSH connection authenticated via a one-time password, used strictly
/// for installing a public key into `~/.ssh/authorized_keys` (`ssh-copy-id` flow).
pub struct PasswordSession {
    target_display: String,
    handle: Handle<ClientHandler>,
    _via: Option<Arc<Session>>,
}

impl PasswordSession {
    /// Installs `pub_line` into the remote user's `~/.ssh/authorized_keys` with
    /// safe `0700`/`0600` permissions and duplicate detection via `key_blob`.
    /// Returns `Ok(true)` if the key was already installed, `Ok(false)` if newly added.
    pub async fn install_authorized_key(
        &self,
        pub_line: &str,
        key_blob: &str,
        sudo_password: Option<&str>,
    ) -> Result<bool> {
        let exec_res = tokio::time::timeout(
            std::time::Duration::from_secs(12),
            self.install_via_exec(pub_line),
        )
        .await
        .map_err(|_| Error::Other("remote exec timed out".into()))
        .and_then(|r| r);

        match exec_res {
            Ok(already) => Ok(already),
            Err(exec_err) => {
                // Fall back to SFTP only when the exec channel itself was unavailable.
                if matches!(exec_err, Error::ChannelFailed { .. }) {
                    debug!("exec channel unavailable ({exec_err}); attempting SFTP fallback");
                    return self.install_via_sftp(pub_line, key_blob).await.map_err(|sftp_err| {
                        Error::Other(format!(
                            "failed to install public key on {} (exec: {exec_err}; sftp fallback: {sftp_err})",
                            self.target_display
                        ))
                    });
                }

                // Only invoke sudo when the remote diagnosis indicates permissions/ownership/immutable
                // attributes blocked unprivileged writes.
                let exec_msg = exec_err.to_string();
                let needs_sudo = exec_msg.contains("is not writable")
                    || exec_msg.contains("cannot create")
                    || exec_msg.contains("cannot chmod")
                    || exec_msg.contains("failed to append")
                    || exec_msg.contains("immutable (+i)");

                if !needs_sudo {
                    return Err(exec_err);
                }

                debug!(
                    "unprivileged key install blocked on {}; attempting surgical sudo",
                    self.target_display
                );
                match tokio::time::timeout(
                    std::time::Duration::from_secs(12),
                    self.install_via_exec_sudo(pub_line, key_blob, sudo_password),
                )
                .await
                .map_err(|_| Error::Other("remote sudo key install timed out".into()))
                .and_then(|r| r)
                {
                    Ok(already) => Ok(already),
                    Err(sudo_err) => Err(Error::Other(format!(
                        "{exec_msg}\n\nSudo attempt also failed:\n{sudo_err}"
                    ))),
                }
            }
        }
    }

    async fn install_via_exec(&self, pub_line: &str) -> Result<bool> {
        let mut channel =
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: self.target_display.clone(),
                    reason: format!("failed to open session channel: {e}"),
                })?;

        // Public key is passed via stdin so it never touches shell quoting.
        // 1. Check read-only first so an already-installed key succeeds without modifying anything.
        // 2. Track created directory/file so any failure cleanly reverses partial changes.
        // 3. On failure, emit a structured diagnostic identifying the exact host state.
        let cmd = concat!(
            "sh -c '",
            "umask 077; ",
            "KEY=$(cat) || exit 1; ",
            "BLOB=$(printf \"%s\" \"$KEY\" | cut -d\" \" -f1,2); ",
            "U=$(id -un 2>/dev/null || whoami); ",
            "UID_N=$(id -u 2>/dev/null || echo \"\"); ",
            "D=\"$HOME/.ssh\"; ",
            "AK=\"$D/authorized_keys\"; ",
            "if [ -f \"$AK\" ] && grep -qF \"$BLOB\" \"$AK\" 2>/dev/null; then ",
            "echo TERMAXAL_ALREADY_PRESENT; exit 0; ",
            "fi; ",
            "CREATED_D=0; CREATED_AK=0; ",
            "_diag() { ",
            "REASON=\"$1\"; ",
            "[ \"$CREATED_AK\" -eq 1 ] && rm -f \"$AK\" 2>/dev/null || true; ",
            "[ \"$CREATED_D\" -eq 1 ] && rmdir \"$D\" 2>/dev/null || true; ",
            "H_LS=$(ls -ld \"$HOME\" 2>&1 || true); ",
            "D_LS=$(ls -ld \"$D\" 2>&1 || true); ",
            "AK_LS=$(ls -ld \"$AK\" 2>&1 || true); ",
            "D_ATTR=$( (lsattr -d \"$D\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"$D\" 2>/dev/null | awk \"{print \\$5}\") || true ); ",
            "AK_ATTR=$( (lsattr \"$AK\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"$AK\" 2>/dev/null | awk \"{print \\$5}\") || true ); ",
            "SSHD_CFG=$( (sshd -T 2>/dev/null | grep -iE \"^(authorizedkeysfile|pubkeyauthentication) \" | tr \"\\n\" \";\") || true ); ",
            "echo \"TERMAXAL_DIAG_BEGIN\"; ",
            "echo \"reason=$REASON\"; ",
            "echo \"user=$U (uid=$UID_N) home=$HOME | ls=$H_LS\"; ",
            "echo \"ssh_dir=$D | ls=$D_LS | attr=${D_ATTR:-n/a}\"; ",
            "echo \"auth_keys=$AK | ls=$AK_LS | attr=${AK_ATTR:-n/a}\"; ",
            "[ -n \"$SSHD_CFG\" ] && echo \"sshd=$SSHD_CFG\"; ",
            "echo \"TERMAXAL_DIAG_END\"; ",
            "exit 1; ",
            "}; ",
            "if [ ! -d \"$D\" ]; then ",
            "(mkdir -p \"$D\" 2>/dev/null && CREATED_D=1) || _diag \"cannot create $D (parent not writable or read-only filesystem)\"; ",
            "chmod 700 \"$D\" 2>/dev/null || _diag \"cannot chmod 700 $D\"; ",
            "else ",
            "case \"$(ls -ld \"$D\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"$D\" 2>/dev/null || _diag \"cannot tighten group/other write bits on $D\";; esac; ",
            "fi; ",
            "if [ ! -f \"$AK\" ]; then ",
            "(touch \"$AK\" 2>/dev/null && CREATED_AK=1) || _diag \"cannot create $AK\"; ",
            "chmod 600 \"$AK\" 2>/dev/null || _diag \"cannot chmod 600 $AK\"; ",
            "else ",
            "case \"$(ls -ld \"$AK\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"$AK\" 2>/dev/null || _diag \"cannot tighten group/other write bits on $AK\";; esac; ",
            "fi; ",
            "[ -w \"$AK\" ] || _diag \"$AK is not writable by $U\"; ",
            "{ [ -s \"$AK\" ] && [ -n \"$(tail -c1 \"$AK\" 2>/dev/null)\" ] && printf \"\\n\" >> \"$AK\"; ",
            "printf \"%s\\n\" \"$KEY\" >> \"$AK\"; } 2>/dev/null || _diag \"failed to append public key to $AK\"; ",
            "(command -v restorecon >/dev/null 2>&1 && restorecon -F \"$D\" \"$AK\" >/dev/null 2>&1) || true; ",
            "echo TERMAXAL_INSTALLED",
            "'"
        );

        channel
            .exec(true, cmd)
            .await
            .map_err(|e| Error::ChannelFailed {
                target: self.target_display.clone(),
                reason: format!("exec rejected: {e}"),
            })?;

        channel
            .data(pub_line.as_bytes())
            .await
            .map_err(|e| Error::Other(format!("failed to send public key over stdin: {e}")))?;
        channel
            .eof()
            .await
            .map_err(|e| Error::Other(format!("failed to send EOF: {e}")))?;

        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let mut exit_status: Option<u32> = None;

        while let Some(msg) = channel.wait().await {
            match msg {
                russh::ChannelMsg::Failure => {
                    return Err(Error::ChannelFailed {
                        target: self.target_display.clone(),
                        reason: "exec request rejected by remote server".into(),
                    });
                }
                russh::ChannelMsg::Data { data } => stdout.extend_from_slice(&data),
                russh::ChannelMsg::ExtendedData { data, .. } => stderr.extend_from_slice(&data),
                russh::ChannelMsg::ExitStatus { exit_status: code } => exit_status = Some(code),
                russh::ChannelMsg::Close => break,
                _ => {}
            }
        }

        let out_str = String::from_utf8_lossy(&stdout);
        let err_str = String::from_utf8_lossy(&stderr);
        if exit_status == Some(0) {
            if out_str.contains("TERMAXAL_ALREADY_PRESENT") {
                return Ok(true);
            }
            if out_str.contains("TERMAXAL_INSTALLED") {
                return Ok(false);
            }
        }

        if let Some(diag) = format_key_install_diagnostic(&self.target_display, &out_str, &err_str)
        {
            return Err(Error::Other(diag));
        }

        Err(Error::Other(format!(
            "remote key install command failed on {} (exit {:?}): {}",
            self.target_display,
            exit_status,
            err_str.trim()
        )))
    }

    async fn install_via_exec_sudo(
        &self,
        pub_line: &str,
        key_blob: &str,
        sudo_password: Option<&str>,
    ) -> Result<bool> {
        let escaped_pub = pub_line.replace('\'', "'\"'\"'");
        let escaped_blob = key_blob.replace('\'', "'\"'\"'");
        // Runs as root via sudo; preserves SUDO_USER's ~/.ssh, unlocks +i/+a (or chflags) only if set,
        // reverses any newly created directory/file on failure, and emits a diagnostic report.
        let inner = format!(
            concat!(
                "umask 077; ",
                "U=\"${{SUDO_USER:-$(whoami)}}\"; ",
                "UID_N=$(id -u 2>/dev/null || echo \"\"); ",
                "H=$(getent passwd \"$U\" 2>/dev/null | cut -d: -f6); ",
                "[ -z \"$H\" ] && H=$(eval printf \"%s\" \"~$U\" 2>/dev/null); ",
                "[ -z \"$H\" ] && H=\"$HOME\"; ",
                "D=\"$H/.ssh\"; AK=\"$D/authorized_keys\"; ",
                "DI=\"\"; DA=\"\"; AI=\"\"; AA=\"\"; D_CF=\"\"; A_CF=\"\"; CREATED_D=0; CREATED_AK=0; ",
                "_restore() {{ ",
                "[ \"$CREATED_AK\" -eq 1 ] && rm -f \"$AK\" 2>/dev/null || true; ",
                "[ \"$CREATED_D\" -eq 1 ] && rmdir \"$D\" 2>/dev/null || true; ",
                "[ -n \"$AI\" ] && chattr +i \"$AK\" 2>/dev/null || true; ",
                "[ -n \"$AA\" ] && chattr +a \"$AK\" 2>/dev/null || true; ",
                "[ -n \"$DI\" ] && chattr +i \"$D\" 2>/dev/null || true; ",
                "[ -n \"$DA\" ] && chattr +a \"$D\" 2>/dev/null || true; ",
                "[ -n \"$A_CF\" ] && chflags \"$A_CF\" \"$AK\" 2>/dev/null || true; ",
                "[ -n \"$D_CF\" ] && chflags \"$D_CF\" \"$D\" 2>/dev/null || true; ",
                "}}; ",
                "_diag() {{ ",
                "_restore; ",
                "H_LS=$(ls -ld \"$H\" 2>&1 || true); ",
                "D_LS=$(ls -ld \"$D\" 2>&1 || true); AK_LS=$(ls -ld \"$AK\" 2>&1 || true); ",
                "D_ATTR=$( (lsattr -d \"$D\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"$D\" 2>/dev/null | awk \"{{print \\$5}}\") || true ); ",
                "AK_ATTR=$( (lsattr \"$AK\" 2>/dev/null | cut -d\" \" -f1) || (ls -ldO \"$AK\" 2>/dev/null | awk \"{{print \\$5}}\") || true ); ",
                "SSHD_CFG=$( (sshd -T 2>/dev/null | grep -iE \"^(authorizedkeysfile|pubkeyauthentication) \" | tr \"\\n\" \";\") || true ); ",
                "echo \"TERMAXAL_DIAG_BEGIN\"; ",
                "echo \"reason=$1\"; ",
                "echo \"user=$U (uid=$UID_N) home=$H | ls=$H_LS\"; ",
                "echo \"ssh_dir=$D | ls=$D_LS | attr=${{D_ATTR:-n/a}}\"; ",
                "echo \"auth_keys=$AK | ls=$AK_LS | attr=${{AK_ATTR:-n/a}}\"; ",
                "[ -n \"$SSHD_CFG\" ] && echo \"sshd=$SSHD_CFG\"; ",
                "echo \"TERMAXAL_DIAG_END\"; ",
                "exit 1; ",
                "}}; ",
                "if command -v chattr >/dev/null 2>&1 && command -v lsattr >/dev/null 2>&1; then ",
                "D_A=$(lsattr -d \"$D\" 2>/dev/null | cut -d\" \" -f1); ",
                "case \"$D_A\" in *i*) DI=1; chattr -i \"$D\" 2>/dev/null || _diag \"cannot clear immutable (+i) on $D\";; esac; ",
                "case \"$D_A\" in *a*) DA=1; chattr -a \"$D\" 2>/dev/null || _diag \"cannot clear append-only (+a) on $D\";; esac; ",
                "AK_A=$(lsattr \"$AK\" 2>/dev/null | cut -d\" \" -f1); ",
                "case \"$AK_A\" in *i*) AI=1; chattr -i \"$AK\" 2>/dev/null || _diag \"cannot clear immutable (+i) on $AK\";; esac; ",
                "case \"$AK_A\" in *a*) AA=1; chattr -a \"$AK\" 2>/dev/null || _diag \"cannot clear append-only (+a) on $AK\";; esac; ",
                "elif command -v chflags >/dev/null 2>&1; then ",
                "D_O=$(ls -ldO \"$D\" 2>/dev/null | awk \"{{print \\$5}}\"); ",
                "case \"$D_O\" in *schg*) D_CF=\"schg\"; chflags noschg \"$D\" 2>/dev/null || _diag \"cannot clear schg on $D\";; *uchg*) D_CF=\"uchg\"; chflags nouchg \"$D\" 2>/dev/null || _diag \"cannot clear uchg on $D\";; esac; ",
                "AK_O=$(ls -ldO \"$AK\" 2>/dev/null | awk \"{{print \\$5}}\"); ",
                "case \"$AK_O\" in *schg*) A_CF=\"schg\"; chflags noschg \"$AK\" 2>/dev/null || _diag \"cannot clear schg on $AK\";; *uchg*) A_CF=\"uchg\"; chflags nouchg \"$AK\" 2>/dev/null || _diag \"cannot clear uchg on $AK\";; esac; ",
                "fi; ",
                "if [ -f \"$AK\" ] && grep -qF '{}' \"$AK\" 2>/dev/null; then ",
                "[ -n \"$AI\" ] && chattr +i \"$AK\" 2>/dev/null || true; [ -n \"$AA\" ] && chattr +a \"$AK\" 2>/dev/null || true; ",
                "[ -n \"$DI\" ] && chattr +i \"$D\" 2>/dev/null || true; [ -n \"$DA\" ] && chattr +a \"$D\" 2>/dev/null || true; ",
                "[ -n \"$A_CF\" ] && chflags \"$A_CF\" \"$AK\" 2>/dev/null || true; [ -n \"$D_CF\" ] && chflags \"$D_CF\" \"$D\" 2>/dev/null || true; ",
                "echo TERMAXAL_ALREADY_PRESENT; exit 0; ",
                "fi; ",
                "if [ ! -d \"$D\" ]; then ",
                "(mkdir -p \"$D\" 2>/dev/null && CREATED_D=1) || _diag \"cannot create $D as root\"; ",
                "chmod 700 \"$D\" 2>/dev/null || _diag \"cannot chmod 700 $D\"; ",
                "else ",
                "case \"$(ls -ld \"$D\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"$D\" 2>/dev/null || _diag \"cannot tighten group/other write bits on $D\";; esac; ",
                "fi; ",
                "if [ ! -f \"$AK\" ]; then ",
                "(touch \"$AK\" 2>/dev/null && CREATED_AK=1) || _diag \"cannot create $AK as root\"; ",
                "chmod 600 \"$AK\" 2>/dev/null || _diag \"cannot chmod 600 $AK\"; ",
                "else ",
                "case \"$(ls -ld \"$AK\" 2>/dev/null)\" in ?????w*|????????w*) chmod go-w \"$AK\" 2>/dev/null || _diag \"cannot tighten group/other write bits on $AK\";; esac; ",
                "fi; ",
                "{{ [ -s \"$AK\" ] && [ -n \"$(tail -c1 \"$AK\" 2>/dev/null)\" ] && printf \"\\n\" >> \"$AK\"; ",
                "printf \"%s\\n\" '{}' >> \"$AK\"; }} 2>/dev/null || _diag \"failed to append public key to $AK as root\"; ",
                "[ -n \"${{SUDO_USER:-}}\" ] && chown \"$U:\" \"$D\" \"$AK\" 2>/dev/null || true; ",
                "(command -v restorecon >/dev/null 2>&1 && restorecon -F \"$D\" \"$AK\" >/dev/null 2>&1) || true; ",
                "[ -n \"$AI\" ] && chattr +i \"$AK\" 2>/dev/null || true; [ -n \"$AA\" ] && chattr +a \"$AK\" 2>/dev/null || true; ",
                "[ -n \"$DI\" ] && chattr +i \"$D\" 2>/dev/null || true; [ -n \"$DA\" ] && chattr +a \"$D\" 2>/dev/null || true; ",
                "[ -n \"$A_CF\" ] && chflags \"$A_CF\" \"$AK\" 2>/dev/null || true; [ -n \"$D_CF\" ] && chflags \"$D_CF\" \"$D\" 2>/dev/null || true; ",
                "echo TERMAXAL_INSTALLED"
            ),
            escaped_blob, escaped_pub
        );
        let escaped_inner = inner.replace('\'', "'\"'\"'");

        match self
            .run_sudo_install_cmd(&format!("sudo -n sh -c '{escaped_inner}'"), None)
            .await
        {
            Ok(already) => Ok(already),
            Err(nopass_err) => {
                if let Some(pw) = sudo_password
                    && !pw.is_empty()
                {
                    return self
                        .run_sudo_install_cmd(
                            &format!("sudo -S -p '' sh -c '{escaped_inner}'"),
                            Some(pw),
                        )
                        .await;
                }
                Err(nopass_err)
            }
        }
    }

    async fn run_sudo_install_cmd(&self, cmd: &str, stdin_pw: Option<&str>) -> Result<bool> {
        let mut channel =
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: self.target_display.clone(),
                    reason: format!("failed to open session channel: {e}"),
                })?;

        channel
            .exec(true, cmd)
            .await
            .map_err(|e| Error::ChannelFailed {
                target: self.target_display.clone(),
                reason: format!("sudo exec rejected: {e}"),
            })?;

        if let Some(pw) = stdin_pw {
            let line = format!("{pw}\n");
            channel
                .data(line.as_bytes())
                .await
                .map_err(|e| Error::Other(format!("failed to send sudo password: {e}")))?;
        }
        channel
            .eof()
            .await
            .map_err(|e| Error::Other(format!("failed to send EOF: {e}")))?;

        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let mut exit_status: Option<u32> = None;

        while let Some(msg) = channel.wait().await {
            match msg {
                russh::ChannelMsg::Failure => {
                    return Err(Error::ChannelFailed {
                        target: self.target_display.clone(),
                        reason: "exec request rejected by remote server".into(),
                    });
                }
                russh::ChannelMsg::Data { data } => stdout.extend_from_slice(&data),
                russh::ChannelMsg::ExtendedData { data, .. } => stderr.extend_from_slice(&data),
                russh::ChannelMsg::ExitStatus { exit_status: code } => exit_status = Some(code),
                russh::ChannelMsg::Close => break,
                _ => {}
            }
        }

        let out_str = String::from_utf8_lossy(&stdout);
        let err_str = String::from_utf8_lossy(&stderr);
        if exit_status == Some(0) {
            if out_str.contains("TERMAXAL_ALREADY_PRESENT") {
                return Ok(true);
            }
            if out_str.contains("TERMAXAL_INSTALLED") {
                return Ok(false);
            }
        }

        if let Some(diag) = format_key_install_diagnostic(&self.target_display, &out_str, &err_str)
        {
            return Err(Error::Other(diag));
        }

        Err(Error::Other(format!(
            "sudo key install failed on {} (exit {:?}): {}",
            self.target_display,
            exit_status,
            err_str.trim()
        )))
    }

    async fn install_via_sftp(&self, pub_line: &str, key_blob: &str) -> Result<bool> {
        use russh_sftp::protocol::{FileAttributes, OpenFlags};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let channel =
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: self.target_display.clone(),
                    reason: format!("failed to open sftp channel: {e}"),
                })?;
        channel
            .request_subsystem(true, "sftp")
            .await
            .map_err(|e| Error::ChannelFailed {
                target: self.target_display.clone(),
                reason: format!("failed to request sftp subsystem: {e}"),
            })?;
        let sftp = russh_sftp::client::SftpSession::new(channel.into_stream())
            .await
            .map_err(|e| Error::Other(format!("sftp init failed: {e}")))?;

        let ssh_dir = ".ssh";
        let _ = sftp.create_dir(ssh_dir).await;
        let _ = sftp
            .set_metadata(
                ssh_dir,
                FileAttributes {
                    permissions: Some(0o700),
                    ..Default::default()
                },
            )
            .await;

        let ak_path = ".ssh/authorized_keys";
        let existing = match sftp.open(ak_path).await {
            Ok(mut f) => {
                let mut buf = String::new();
                let _ = f.read_to_string(&mut buf).await;
                buf
            }
            Err(_) => String::new(),
        };

        if existing.lines().any(|line| line.contains(key_blob)) {
            let _ = sftp
                .set_metadata(
                    ak_path,
                    FileAttributes {
                        permissions: Some(0o600),
                        ..Default::default()
                    },
                )
                .await;
            return Ok(true);
        }

        let mut updated = existing;
        if !updated.is_empty() && !updated.ends_with('\n') {
            updated.push('\n');
        }
        updated.push_str(pub_line);
        updated.push('\n');

        let mut f = sftp
            .open_with_flags(
                ak_path,
                OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE,
            )
            .await
            .map_err(|e| Error::Other(format!("failed to open {ak_path}: {e}")))?;
        f.write_all(updated.as_bytes())
            .await
            .map_err(|e| Error::Other(format!("failed to write {ak_path}: {e}")))?;
        f.flush()
            .await
            .map_err(|e| Error::Other(format!("failed to flush {ak_path}: {e}")))?;
        drop(f);

        let _ = sftp
            .set_metadata(
                ak_path,
                FileAttributes {
                    permissions: Some(0o600),
                    ..Default::default()
                },
            )
            .await;

        Ok(false)
    }

    pub async fn disconnect(self) {
        let _ = self
            .handle
            .disconnect(Disconnect::ByApplication, "key setup complete", "en")
            .await;
    }
}

async fn authenticate_with_password(
    handle: &mut Handle<ClientHandler>,
    target: &ResolvedTarget,
    password: &SecretString,
) -> Result<()> {
    let user = target.user.clone();
    let mut tried = Vec::new();
    let mut methods: Vec<String>;

    tried.push("password".to_string());
    match handle
        .authenticate_password(&user, password.as_str())
        .await?
    {
        russh::client::AuthResult::Success => return Ok(()),
        russh::client::AuthResult::Failure {
            remaining_methods, ..
        } => {
            methods = remaining_methods
                .iter()
                .map(|m| format!("{m:?}").to_lowercase())
                .collect();
        }
    }

    // Some servers (e.g. PAM / macOS sshd) require keyboard-interactive for password auth.
    let allows_kbi = methods.is_empty()
        || methods
            .iter()
            .any(|m| m.contains("keyboard") || m.contains("interactive"));
    if allows_kbi {
        tried.push("keyboard-interactive".to_string());
        if let Ok(mut resp) = handle
            .authenticate_keyboard_interactive_start(&user, None::<String>)
            .await
        {
            for _ in 0..4 {
                match resp {
                    russh::client::KeyboardInteractiveAuthResponse::Success => return Ok(()),
                    russh::client::KeyboardInteractiveAuthResponse::Failure {
                        remaining_methods,
                        ..
                    } => {
                        let next: Vec<String> = remaining_methods
                            .iter()
                            .map(|m| format!("{m:?}").to_lowercase())
                            .collect();
                        if !next.is_empty() {
                            methods = next;
                        }
                        break;
                    }
                    russh::client::KeyboardInteractiveAuthResponse::InfoRequest {
                        prompts, ..
                    } => {
                        let answers: Vec<String> = prompts
                            .iter()
                            .map(|_| password.as_str().to_string())
                            .collect();
                        match handle
                            .authenticate_keyboard_interactive_respond(answers)
                            .await
                        {
                            Ok(next) => resp = next,
                            Err(_) => break,
                        }
                    }
                }
            }
        }
    }

    Err(Error::AuthFailed {
        user,
        host: format!("{}:{}", target.host, target.port),
        tried,
        user_source: target.user_source.clone(),
        methods,
    })
}

fn format_key_install_diagnostic(target: &str, out: &str, err: &str) -> Option<String> {
    let start = out.find("TERMAXAL_DIAG_BEGIN")?;
    let body = &out[start..];
    let end = body.find("TERMAXAL_DIAG_END").unwrap_or(body.len());
    let block = &body[..end];

    let mut reason = String::new();
    let mut user_line = String::new();
    let mut ssh_dir_line = String::new();
    let mut auth_keys_line = String::new();
    let mut sshd_line = String::new();
    let mut hints = Vec::new();

    for line in block.lines() {
        let line = line.trim();
        if let Some(v) = line.strip_prefix("reason=") {
            reason = v.to_string();
        } else if let Some(v) = line.strip_prefix("user=") {
            user_line = v.to_string();
            if let Some(ls_part) = v.split("ls=").nth(1) {
                // Byte-wise: the token comes from remote output and may not be
                // ASCII, so `str` slicing could panic on a char boundary.
                let mode = ls_part.split_whitespace().next().unwrap_or("").as_bytes();
                if mode.len() >= 10 && (mode[5] == b'w' || mode[8] == b'w') {
                    hints.push("$HOME has group/world write permissions; OpenSSH StrictModes may reject authorized_keys.");
                }
            }
        } else if let Some(v) = line.strip_prefix("ssh_dir=") {
            ssh_dir_line = v.to_string();
            if let Some(attr) = v.split("attr=").nth(1).map(str::trim)
                && attr != "n/a"
                && !attr.is_empty()
            {
                if attr.contains("uchg") || attr.contains("schg") {
                    hints.push(
                        "~/.ssh has a BSD/macOS immutable flag (`uchg`/`schg`) set (`chflags`).",
                    );
                } else if attr.contains('-') {
                    if attr.contains('i') {
                        hints.push("~/.ssh has the immutable (+i) attribute set (requires `sudo chattr -i ~/.ssh`).");
                    }
                    if attr.contains('a') {
                        hints.push("~/.ssh has the append-only (+a) attribute set (requires `sudo chattr -a ~/.ssh`).");
                    }
                }
            }
        } else if let Some(v) = line.strip_prefix("auth_keys=") {
            auth_keys_line = v.to_string();
            if let Some(attr) = v.split("attr=").nth(1).map(str::trim)
                && attr != "n/a"
                && !attr.is_empty()
            {
                if attr.contains("uchg") || attr.contains("schg") {
                    hints.push("~/.ssh/authorized_keys has a BSD/macOS immutable flag (`uchg`/`schg`) set (`chflags`).");
                } else if attr.contains('-') {
                    if attr.contains('i') {
                        hints.push("~/.ssh/authorized_keys has the immutable (+i) attribute set (requires `sudo chattr -i ~/.ssh/authorized_keys`).");
                    }
                    if attr.contains('a') {
                        hints.push("~/.ssh/authorized_keys has the append-only (+a) attribute set (requires `sudo chattr -a ~/.ssh/authorized_keys`).");
                    }
                }
            }
        } else if let Some(v) = line.strip_prefix("sshd=") {
            sshd_line = v.to_string();
            if v.contains("pubkeyauthentication no") {
                hints.push("sshd has `PubkeyAuthentication no` configured.");
            }
        }
    }

    let trimmed_err = err.trim();
    if trimmed_err.contains("requiretty") || trimmed_err.contains("must have a tty") {
        hints.push("sudoers has `Defaults requiretty`, blocking non-TTY `sudo -S`.");
    }
    if trimmed_err.contains("not in the sudoers") {
        hints.push("Remote user is not in `/etc/sudoers`.");
    }
    if trimmed_err.contains("Read-only file system") {
        hints.push("Target filesystem is mounted read-only.");
    }

    let mut report = format!(
        "Public key install aborted on {target} (partial changes reversed).\nReason: {}",
        if reason.is_empty() {
            "write failed"
        } else {
            &reason
        }
    );
    if !user_line.is_empty() {
        report.push_str(&format!("\nRemote user: {user_line}"));
    }
    if !ssh_dir_line.is_empty() {
        report.push_str(&format!("\nSSH dir:     {ssh_dir_line}"));
    }
    if !auth_keys_line.is_empty() {
        report.push_str(&format!("\nAuth keys:   {auth_keys_line}"));
    }
    if !sshd_line.is_empty() {
        report.push_str(&format!("\nSSHD config: {sshd_line}"));
    }
    if !hints.is_empty() {
        report.push_str("\nDetected cause:");
        for h in hints {
            report.push_str(&format!("\n  - {h}"));
        }
    }
    if !trimmed_err.is_empty() {
        report.push_str(&format!("\nStderr: {trimmed_err}"));
    }
    Some(report)
}

#[cfg(test)]
mod key_install_diag_tests {
    use super::format_key_install_diagnostic as diag;

    fn block(lines: &[&str]) -> String {
        let mut s = String::from("noise before\nTERMAXAL_DIAG_BEGIN\n");
        for l in lines {
            s.push_str(l);
            s.push('\n');
        }
        s.push_str("TERMAXAL_DIAG_END\ntrailing noise reason=ignored\n");
        s
    }

    #[test]
    fn none_without_diag_block() {
        assert_eq!(diag("host", "all good\n", "some stderr"), None);
    }

    #[test]
    fn minimal_block_uses_default_reason() {
        let r = diag("me@h", &block(&[]), "").unwrap();
        assert_eq!(
            r,
            "Public key install aborted on me@h (partial changes reversed).\nReason: write failed"
        );
    }

    #[test]
    fn full_block_is_summarised_with_hints() {
        let out = block(&[
            "reason=authorized_keys not writable",
            "user=bob (uid=1000) home=/home/bob | ls=drwxrwxr-x 2 bob bob 4096 /home/bob",
            "ssh_dir=/home/bob/.ssh | ls=drwx------ | attr=----i---------e----",
            "auth_keys=/home/bob/.ssh/authorized_keys | ls=-rw------- | attr=n/a",
            "sshd=pubkeyauthentication no",
        ]);
        let r = diag(
            "bob@h",
            &out,
            "  sudo: sorry, you must have a tty to run sudo \n",
        )
        .unwrap();
        assert!(
            r.contains("\nReason: authorized_keys not writable\n"),
            "{r}"
        );
        assert!(r.contains("\nRemote user: bob (uid=1000)"), "{r}");
        assert!(r.contains("\nSSH dir:     /home/bob/.ssh"), "{r}");
        assert!(
            r.contains("\nAuth keys:   /home/bob/.ssh/authorized_keys"),
            "{r}"
        );
        assert!(r.contains("\nSSHD config: pubkeyauthentication no"), "{r}");
        assert!(r.contains("$HOME has group/world write permissions"), "{r}");
        assert!(r.contains("~/.ssh has the immutable (+i)"), "{r}");
        assert!(
            !r.contains("authorized_keys has the immutable"),
            "attr=n/a: {r}"
        );
        assert!(r.contains("`PubkeyAuthentication no`"), "{r}");
        assert!(r.contains("`Defaults requiretty`"), "{r}");
        assert!(
            r.ends_with("\nStderr: sudo: sorry, you must have a tty to run sudo"),
            "{r}"
        );
        // Lines after TERMAXAL_DIAG_END are not parsed.
        assert!(!r.contains("ignored"), "{r}");
    }

    #[test]
    fn bsd_flags_and_append_only() {
        let out = block(&[
            "ssh_dir=/u/.ssh | ls=drwx------ | attr=uchg",
            "auth_keys=/u/.ssh/authorized_keys | ls=-rw------- | attr=-----a--------",
        ]);
        let r = diag("h", &out, "").unwrap();
        assert!(r.contains("~/.ssh has a BSD/macOS immutable flag"), "{r}");
        assert!(
            r.contains("authorized_keys has the append-only (+a)"),
            "{r}"
        );
    }

    #[test]
    fn stderr_hints() {
        let r = diag(
            "h",
            &block(&[]),
            "bob is not in the sudoers file.\ntouch: Read-only file system",
        )
        .unwrap();
        assert!(r.contains("not in `/etc/sudoers`"), "{r}");
        assert!(r.contains("mounted read-only"), "{r}");
    }

    #[test]
    fn private_home_has_no_permission_hint() {
        let out = block(&["user=bob (uid=1) home=/h | ls=drwx------ 2 bob bob"]);
        let r = diag("h", &out, "").unwrap();
        assert!(!r.contains("Detected cause"), "{r}");
    }

    #[test]
    fn non_ascii_mode_token_does_not_panic() {
        // Remote output is untrusted; a multi-byte char straddling the
        // permission columns used to panic on a non-char-boundary slice.
        let out = block(&["user=bob (uid=1) home=/h | ls=drwxé-xr-xx 2 bob"]);
        let r = diag("h", &out, "").unwrap();
        assert!(r.contains("Remote user: bob"), "{r}");
    }
}

#[cfg(test)]
mod helper_tests {
    use super::*;

    #[test]
    fn secret_string_debug_is_redacted_and_value_accessible() {
        let s = SecretString::new("hunter2");
        assert_eq!(s.as_str(), "hunter2");
        let dbg = format!("{s:?}");
        assert_eq!(dbg, "<redacted>");
        assert!(!dbg.contains("hunter2"));
        assert_eq!(SecretString::default().as_str(), "");
        assert_eq!(s.clone().as_str(), "hunter2");
    }

    #[test]
    fn create_private_dir_creates_nested_dirs_and_is_idempotent() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("a").join("b");
        create_private_dir(&dir);
        assert!(dir.is_dir());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700);
        }
        // Existing directories are left untouched.
        let marker = dir.join("keep");
        std::fs::write(&marker, b"x").unwrap();
        create_private_dir(&dir);
        assert!(marker.exists());
    }
}
