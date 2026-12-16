//! Transport-agnostic JSON-RPC dispatch plus Unix-socket server and client.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::Notify;
use tracing::{debug, warn};

use crate::error::code;
use crate::protocol::{
    HandoffCreateParams, HandoffCreateResult, HandoffResolveParams, JSONRPC, LeaseParams, Request,
    Response, RpcError, SftpCopyParams, SftpListParams, SftpMkdirParams, SftpReadParams,
    SftpRemoveParams, SftpRenameParams, SftpSetstatParams, SftpStatParams, SftpWalkParams,
    SftpWriteParams, ShellKillParams, ShellList, ShellOpenParams, ShellResizeParams,
    ShellStreamParams, ShellStreamResult, TunnelIdParams, TunnelList, TunnelUpParams,
    VaultApplyPresetParams, VaultChangePassphraseParams, VaultGetCredentialParams, VaultHost,
    VaultPassphraseParams, VaultPreset, VaultRemoveCredentialParams, VaultRemoveHostParams,
    VaultRemovePresetParams, VaultSetCredentialParams, VaultSyncConfig, method,
};
use crate::tunnel::{Engine, OwnerId};

/// Max bytes per request line.
const MAX_LINE: u64 = 1 << 20;

static NEXT_OWNER: AtomicU64 = AtomicU64::new(1);

/// Routes JSON-RPC requests to the engine. Shared by all connections.
pub struct Dispatcher {
    pub engine: Arc<Engine>,
    pub socket_display: String,
    pub shutdown: Arc<Notify>,
}

fn params<T: DeserializeOwned>(v: Value) -> Result<T, RpcError> {
    let v = if v.is_null() { json!({}) } else { v };
    serde_json::from_value(v).map_err(|e| RpcError {
        code: code::INVALID_PARAMS,
        message: e.to_string(),
        data: None,
    })
}

fn to_value<T: Serialize>(r: crate::Result<T>) -> Result<Value, RpcError> {
    match r {
        Ok(v) => Ok(serde_json::to_value(v).expect("serializable")),
        Err(e) => Err(RpcError::from(&e)),
    }
}

impl Dispatcher {
    pub async fn handle(&self, req: Request, owner: OwnerId) -> Result<Value, RpcError> {
        let e = &self.engine;
        match req.method.as_str() {
            method::DAEMON_STATUS => {
                Ok(serde_json::to_value(e.status(self.socket_display.clone()).await).unwrap())
            }
            method::DAEMON_SHUTDOWN => {
                self.shutdown.notify_one();
                Ok(json!({}))
            }
            method::TUNNEL_UP => {
                let p: TunnelUpParams = params(req.params)?;
                to_value(e.tunnel_up(p, Some(owner)).await)
            }
            method::TUNNEL_RELEASE => {
                let p: LeaseParams = params(req.params)?;
                to_value(e.tunnel_release(p.lease_id))
            }
            method::TUNNEL_DOWN => {
                let p: TunnelIdParams = params(req.params)?;
                to_value(e.tunnel_down(p.id))
            }
            method::TUNNEL_LIST => to_value(Ok(TunnelList {
                tunnels: e.tunnel_list(),
            })),
            method::SFTP_LIST => {
                let p: SftpListParams = params(req.params)?;
                to_value(e.sftp_list(p).await)
            }
            method::SFTP_READ => {
                let p: SftpReadParams = params(req.params)?;
                to_value(e.sftp_read(p).await)
            }
            method::SFTP_WRITE => {
                let p: SftpWriteParams = params(req.params)?;
                to_value(e.sftp_write(p).await)
            }
            method::SFTP_REMOVE => {
                let p: SftpRemoveParams = params(req.params)?;
                to_value(e.sftp_remove(p).await.map(|_| json!({"removed": true})))
            }
            method::SFTP_MKDIR => {
                let p: SftpMkdirParams = params(req.params)?;
                to_value(e.sftp_mkdir(p).await.map(|_| json!({"created": true})))
            }
            method::SFTP_STAT => {
                let p: SftpStatParams = params(req.params)?;
                to_value(e.sftp_stat(p).await)
            }
            method::SFTP_WALK => {
                let p: SftpWalkParams = params(req.params)?;
                to_value(e.sftp_walk(p).await)
            }
            method::SFTP_RENAME => {
                let p: SftpRenameParams = params(req.params)?;
                to_value(e.sftp_rename(p).await.map(|_| json!({"renamed": true})))
            }
            method::SFTP_SETSTAT => {
                let p: SftpSetstatParams = params(req.params)?;
                to_value(e.sftp_setstat(p).await.map(|_| json!({"updated": true})))
            }
            method::SFTP_COPY => {
                let p: SftpCopyParams = params(req.params)?;
                to_value(e.sftp_copy(p).await)
            }
            method::SHELL_OPEN => {
                let p: ShellOpenParams = params(req.params)?;
                to_value(e.shell_open(p).await)
            }
            method::DIAGNOSE_CONNECT => {
                let p: crate::diag::DiagnoseParams = params(req.params)?;
                to_value(Ok(e.diagnose_connect(p).await))
            }
            method::SHELL_RESIZE => {
                let p: ShellResizeParams = params(req.params)?;
                to_value(e.shell_resize(p).await.map(|_| json!({"resized": true})))
            }
            method::SHELL_KILL => {
                let p: ShellKillParams = params(req.params)?;
                to_value(e.shell_kill(p).await.map(|_| json!({"killed": true})))
            }
            method::SHELL_LIST => to_value(Ok(ShellList {
                shells: e.shell_list().await,
            })),
            method::VAULT_STATUS => to_value(Ok(e.vault_mgr.status())),
            method::VAULT_INIT => {
                let p: VaultPassphraseParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .init(&p.passphrase)
                        .map(|_| json!({"initialized": true})),
                )
            }
            method::VAULT_UNLOCK => {
                let p: VaultPassphraseParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .unlock(&p.passphrase)
                        .map(|_| e.vault_mgr.status()),
                )
            }
            method::VAULT_LOCK => {
                e.vault_mgr.lock();
                Ok(json!({"locked": true}))
            }
            method::VAULT_LIST => to_value(e.vault_mgr.list()),
            method::VAULT_ADD_HOST => {
                let p: VaultHost = params(req.params)?;
                to_value(e.vault_mgr.add_host(p).map(|_| json!({"added": true})))
            }
            method::VAULT_REMOVE_HOST => {
                let p: VaultRemoveHostParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .remove_host(&p.alias)
                        .map(|removed| json!({"removed": removed})),
                )
            }
            method::VAULT_ADD_PRESET => {
                let p: VaultPreset = params(req.params)?;
                to_value(e.vault_mgr.add_preset(p).map(|_| json!({"added": true})))
            }
            method::VAULT_REMOVE_PRESET => {
                let p: VaultRemovePresetParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .remove_preset(&p.name)
                        .map(|removed| json!({"removed": removed})),
                )
            }
            method::VAULT_SET_CREDENTIAL => {
                let p: VaultSetCredentialParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .set_credential(&p.key, &p.value)
                        .map(|_| json!({"saved": true})),
                )
            }
            method::VAULT_GET_CREDENTIAL => {
                let p: VaultGetCredentialParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .get_credential(&p.key)
                        .map(|v| json!({"value": v})),
                )
            }
            method::VAULT_REMOVE_CREDENTIAL => {
                let p: VaultRemoveCredentialParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .remove_credential(&p.key)
                        .map(|removed| json!({"removed": removed})),
                )
            }
            method::VAULT_CHANGE_PASSPHRASE => {
                let p: VaultChangePassphraseParams = params(req.params)?;
                to_value(
                    e.vault_mgr
                        .change_passphrase(&p.old_passphrase, &p.new_passphrase)
                        .map(|_| json!({"changed": true})),
                )
            }
            method::VAULT_APPLY_PRESET => {
                let p: VaultApplyPresetParams = params(req.params)?;
                to_value(e.vault_apply_preset(p, Some(owner)).await)
            }
            method::VAULT_SYNC_STATUS => to_value(Ok(e.vault_mgr.sync_status())),
            method::VAULT_SYNC_CONFIG => {
                let p: VaultSyncConfig = params(req.params)?;
                to_value(e.vault_mgr.configure_sync(p))
            }
            method::VAULT_SYNC_PUSH => {
                to_value(e.vault_mgr.sync_push().map(|_| json!({"pushed": true})))
            }
            method::VAULT_SYNC_PULL => to_value(
                e.vault_mgr
                    .sync_pull()
                    .map(|updated| json!({"pulled": true, "updated": updated})),
            ),
            method::HANDOFF_CREATE => {
                let p: HandoffCreateParams = params(req.params)?;
                let payload = crate::handoff::HandoffPayload::new(
                    p.host,
                    p.command,
                    p.cwd,
                    p.shell_id,
                    p.active_tunnels,
                );
                let uri = payload.to_uri().map_err(|e| RpcError {
                    code: code::INTERNAL,
                    message: e.to_string(),
                    data: None,
                })?;
                let token = payload.encode_token().map_err(|e| RpcError {
                    code: code::INTERNAL,
                    message: e.to_string(),
                    data: None,
                })?;
                to_value(Ok(HandoffCreateResult {
                    token,
                    uri,
                    expires_in_secs: crate::handoff::DEFAULT_HANDOFF_TTL_SECS,
                }))
            }
            method::HANDOFF_RESOLVE => {
                let p: HandoffResolveParams = params(req.params)?;
                let payload =
                    crate::handoff::HandoffPayload::decode(&p.token, None).map_err(|e| {
                        RpcError {
                            code: code::INVALID_PARAMS,
                            message: e.to_string(),
                            data: None,
                        }
                    })?;
                to_value(Ok(payload))
            }
            method::PROBE_INTERFACES => to_value(Ok(crate::probe::detect_interfaces())),
            method::PROBE_SCAN => {
                let p: crate::probe::ProbeScanParams = params(req.params)?;
                to_value(crate::probe::run_probe_scan(p).await)
            }
            method::KEY_LIST => to_value(crate::keymgr::list_keys(None)),
            method::KEY_GENERATE => {
                let p: crate::keymgr::KeyGenParams = params(req.params)?;
                to_value(crate::keymgr::generate_key_pair(p))
            }
            method::KEY_EXPORT => {
                let p: crate::keymgr::KeyExportParams = params(req.params)?;
                to_value(crate::keymgr::export_key(&p.name_or_path))
            }
            method::KEY_INSTALL => {
                let p: crate::keymgr::KeyInstallParams = params(req.params)?;
                to_value(self.engine.install_key(p).await)
            }
            method::IMPORT_DETECT => {
                let p: crate::protocol::ImportDetectParams = params(req.params)?;
                let fmt = crate::importer::detect_format(&p.content, p.file_hint.as_deref());
                Ok(json!({ "format": format!("{:?}", fmt).to_ascii_lowercase() }))
            }
            method::IMPORT_PARSE => {
                let p: crate::protocol::ImportParseParams = params(req.params)?;
                let fmt = p
                    .format
                    .parse::<crate::importer::ImportFormat>()
                    .map_err(|e| RpcError {
                        code: code::INVALID_PARAMS,
                        message: e.to_string(),
                        data: None,
                    })?;
                to_value(crate::importer::parse_import(
                    &p.content,
                    fmt,
                    p.source_name.as_deref(),
                ))
            }
            method::IMPORT_SCAN_DESKTOP => to_value(Ok(crate::importer::scan_desktop())),
            method::IMPORT_COMMIT => {
                let p: crate::protocol::ImportCommitParams = params(req.params)?;
                let mut notes = Vec::new();
                let mut saved_to_vault = false;
                let mut saved_to_ssh = false;
                let hosts_len = p.hosts.len();
                let presets_len = p.presets.len();

                if p.to_vault {
                    if e.vault_mgr.is_unlocked() {
                        let h_count = e.vault_mgr.add_hosts(p.hosts.clone())?;
                        let p_count = e.vault_mgr.add_presets(p.presets.clone())?;
                        saved_to_vault = true;
                        notes.push(format!(
                            "Saved {h_count} hosts and {p_count} presets into vault."
                        ));
                    } else {
                        notes
                            .push("Vault is locked or uninitialized; skipped vault commit.".into());
                    }
                }

                if p.to_ssh_config {
                    if let Err(err) = crate::importer::append_to_ssh_config(&p.hosts) {
                        notes.push(format!("Failed to write ~/.ssh/config: {err}"));
                    } else {
                        saved_to_ssh = true;
                        notes.push(format!(
                            "Appended {} hosts to ~/.ssh/config.",
                            p.hosts.len()
                        ));
                    }
                }

                to_value(Ok(crate::protocol::ImportCommitResult {
                    hosts_imported: hosts_len,
                    presets_imported: presets_len,
                    saved_to_vault,
                    saved_to_ssh_config: saved_to_ssh,
                    notes,
                }))
            }
            method::IMPORT_KEY => {
                let p: crate::protocol::ImportKeyParams = params(req.params)?;
                let path = crate::importer::save_imported_key(
                    &p.name,
                    &p.private_key,
                    p.public_key.as_deref(),
                )?;
                Ok(json!({ "saved": true, "path": path.display().to_string() }))
            }
            m => Err(RpcError {
                code: code::METHOD_NOT_FOUND,
                message: format!("unknown method '{m}'"),
                data: None,
            }),
        }
    }

    /// Serve one client until it disconnects, then release its leases.
    pub async fn serve_connection<S>(self: Arc<Self>, stream: S)
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        let owner = NEXT_OWNER.fetch_add(1, Ordering::Relaxed);
        let (r, mut w) = tokio::io::split(stream);
        let mut reader = BufReader::new(r);
        let mut line = String::new();
        loop {
            line.clear();
            let n = match (&mut reader).take(MAX_LINE).read_line(&mut line).await {
                Ok(n) => n,
                Err(e) => {
                    debug!("client {owner} read error: {e}");
                    break;
                }
            };
            if n == 0 {
                break;
            }
            if !line.ends_with('\n') && n as u64 >= MAX_LINE {
                warn!("client {owner} sent an oversized request; dropping");
                break;
            }
            if line.trim().is_empty() {
                continue;
            }
            let resp = match serde_json::from_str::<Request>(&line) {
                Err(e) => Some(Response::err(
                    Value::Null,
                    RpcError {
                        code: code::PARSE_ERROR,
                        message: e.to_string(),
                        data: None,
                    },
                )),
                Ok(req) if req.jsonrpc != JSONRPC => Some(Response::err(
                    req.id.unwrap_or(Value::Null),
                    RpcError {
                        code: code::INVALID_REQUEST,
                        message: "jsonrpc must be \"2.0\"".into(),
                        data: None,
                    },
                )),
                Ok(req) if req.method == method::SHELL_STREAM => {
                    let req_id = req.id.unwrap_or(Value::Null);
                    let p: ShellStreamParams = match params(req.params) {
                        Ok(p) => p,
                        Err(e) => {
                            let resp = Response::err(req_id, e);
                            let mut buf = serde_json::to_vec(&resp).unwrap();
                            buf.push(b'\n');
                            let _ = w.write_all(&buf).await;
                            continue;
                        }
                    };
                    let shell = match self.engine.get_shell(p.shell_id).await {
                        Some(s) if s.is_alive() => s,
                        _ => {
                            let resp = Response::err(
                                req_id,
                                RpcError {
                                    code: code::INVALID_PARAMS,
                                    message: format!(
                                        "shell session {} not found or inactive",
                                        p.shell_id
                                    ),
                                    data: None,
                                },
                            );
                            let mut buf = serde_json::to_vec(&resp).unwrap();
                            buf.push(b'\n');
                            let _ = w.write_all(&buf).await;
                            continue;
                        }
                    };

                    let res = ShellStreamResult {
                        connected: true,
                        shell_id: shell.id,
                        cols: shell.cols.load(Ordering::Relaxed) as u32,
                        rows: shell.rows.load(Ordering::Relaxed) as u32,
                    };
                    let resp = Response::ok(req_id, serde_json::to_value(&res).unwrap());
                    let mut buf = serde_json::to_vec(&resp).unwrap();
                    buf.push(b'\n');
                    if w.write_all(&buf).await.is_err() || w.flush().await.is_err() {
                        break;
                    }

                    // Upgrade connection to live bidirectional terminal streaming
                    shell.attached_clients.fetch_add(1, Ordering::Relaxed);

                    if p.replay {
                        let (replay, in_alt) = shell.get_replay(true).await;
                        if !replay.is_empty()
                            && (w.write_all(&replay).await.is_err() || w.flush().await.is_err())
                        {
                            shell.attached_clients.fetch_sub(1, Ordering::Relaxed);
                            break;
                        }
                        if in_alt {
                            // Full-screen app (tmux/vim/...): ask it to repaint cleanly.
                            shell.force_redraw().await;
                        }
                    }

                    let leftover = reader.buffer().to_vec();
                    if !leftover.is_empty() {
                        let _ = shell.stdin_tx.send(leftover).await;
                    }

                    let mut bcast = shell.subscribe();
                    let mut client_w = w;
                    let size_events = p.size_events;
                    let write_task = async move {
                        while let Ok(data) = bcast.recv().await {
                            if !size_events && data.starts_with(crate::shell::SIZE_NOTICE_PREFIX) {
                                continue;
                            }
                            if client_w.write_all(&data).await.is_err()
                                || client_w.flush().await.is_err()
                            {
                                break;
                            }
                        }
                    };

                    let stdin_tx = shell.stdin_tx.clone();
                    let read_task = async move {
                        let mut in_buf = vec![0u8; 4096];
                        loop {
                            match reader.read(&mut in_buf).await {
                                Ok(0) => break,
                                Ok(n) => {
                                    if stdin_tx.send(in_buf[..n].to_vec()).await.is_err() {
                                        break;
                                    }
                                }
                                Err(_) => break,
                            }
                        }
                    };

                    tokio::select! {
                        _ = write_task => {}
                        _ = read_task => {}
                    }

                    shell.attached_clients.fetch_sub(1, Ordering::Relaxed);
                    break;
                }
                Ok(req) => {
                    let id = req.id.clone();
                    debug!("client {owner} -> {}", req.method);
                    let out = self.handle(req, owner).await;
                    // Requests without an id are notifications: no reply.
                    id.map(|id| match out {
                        Ok(v) => Response::ok(id, v),
                        Err(e) => Response::err(id, e),
                    })
                }
            };
            if let Some(resp) = resp {
                let mut buf = serde_json::to_vec(&resp).expect("serializable");
                buf.push(b'\n');
                if w.write_all(&buf).await.is_err() {
                    break;
                }
            }
        }
        self.engine.release_owner(owner);
        debug!("client {owner} disconnected");
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ClientError {
    #[error("{0}")]
    Io(#[from] std::io::Error),
    #[error("{}", .0.message)]
    Rpc(RpcError),
    #[error("protocol error: {0}")]
    Protocol(String),
}

impl ClientError {
    pub fn rpc_code(&self) -> Option<i64> {
        match self {
            ClientError::Rpc(e) => Some(e.code),
            _ => None,
        }
    }
}

/// Minimal async client. Keep it alive for as long as connection-scoped
/// leases should stay up.
pub struct Client<S> {
    reader: BufReader<tokio::io::ReadHalf<S>>,
    writer: tokio::io::WriteHalf<S>,
    next_id: u64,
}

/// The platform's local IPC stream: a Unix-domain socket, or a named-pipe
/// client on Windows.
#[cfg(unix)]
pub type LocalStream = tokio::net::UnixStream;
#[cfg(windows)]
pub type LocalStream = tokio::net::windows::named_pipe::NamedPipeClient;
#[cfg(not(any(unix, windows)))]
pub type LocalStream = tokio::net::TcpStream;

#[cfg(unix)]
impl Client<LocalStream> {
    pub async fn connect(path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        Ok(Self::new(tokio::net::UnixStream::connect(path).await?))
    }
}

#[cfg(windows)]
impl Client<LocalStream> {
    /// Connect to the daemon's named pipe. A missing pipe surfaces as
    /// `ErrorKind::NotFound` (so callers can auto-spawn, as with a missing
    /// socket). All instances busy is retried briefly. The server process must
    /// run as the current user, so a pipe name squatted by another account
    /// cannot impersonate termaxald.
    pub async fn connect(path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        use std::os::windows::io::AsRawHandle;
        use tokio::net::windows::named_pipe::ClientOptions;
        const ERROR_PIPE_BUSY: i32 = 231;

        let name = path.as_ref().as_os_str();
        let mut attempts = 0;
        let pipe = loop {
            match ClientOptions::new().open(name) {
                Ok(p) => break p,
                Err(e) if e.raw_os_error() == Some(ERROR_PIPE_BUSY) && attempts < 40 => {
                    attempts += 1;
                    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                }
                Err(e) => return Err(e),
            }
        };
        if !crate::win::pipe_peer_is_current_user(pipe.as_raw_handle(), false)? {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "{} is served by a process of another user; refusing to connect",
                    path.as_ref().display()
                ),
            ));
        }
        Ok(Self::new(pipe))
    }
}

#[cfg(not(any(unix, windows)))]
impl Client<LocalStream> {
    pub async fn connect(_path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "termaxald IPC is not supported on this platform",
        ))
    }
}

impl<S: AsyncRead + AsyncWrite> Client<S> {
    pub fn new(stream: S) -> Self {
        let (r, w) = tokio::io::split(stream);
        Self {
            reader: BufReader::new(r),
            writer: w,
            next_id: 0,
        }
    }

    pub fn into_parts(self) -> (BufReader<tokio::io::ReadHalf<S>>, tokio::io::WriteHalf<S>) {
        (self.reader, self.writer)
    }

    pub async fn call<R: DeserializeOwned>(
        &mut self,
        method: &str,
        params: impl Serialize,
    ) -> Result<R, ClientError> {
        self.next_id += 1;
        let id = self.next_id;
        let req = Request {
            jsonrpc: JSONRPC.into(),
            id: Some(json!(id)),
            method: method.into(),
            params: serde_json::to_value(params)
                .map_err(|e| ClientError::Protocol(e.to_string()))?,
        };
        let mut buf = serde_json::to_vec(&req).expect("serializable");
        buf.push(b'\n');
        self.writer.write_all(&buf).await?;
        let mut line = String::new();
        loop {
            line.clear();
            if self.reader.read_line(&mut line).await? == 0 {
                return Err(ClientError::Protocol("daemon closed the connection".into()));
            }
            let resp: Response = serde_json::from_str(&line)
                .map_err(|e| ClientError::Protocol(format!("bad response: {e}")))?;
            if resp.id != json!(id) {
                continue; // stray notification / stale reply
            }
            if let Some(err) = resp.error {
                return Err(ClientError::Rpc(err));
            }
            let v = resp.result.unwrap_or(Value::Null);
            return serde_json::from_value(v)
                .map_err(|e| ClientError::Protocol(format!("unexpected result: {e}")));
        }
    }
}

#[cfg(test)]
mod client_tests {
    use super::*;
    use tokio::io::DuplexStream;

    /// Fake daemon: reads one request line, then writes each of `replies`
    /// (already newline-free JSON or garbage), each followed by `\n`.
    fn fake_daemon(
        server: DuplexStream,
        replies: impl FnOnce(&Request) -> Vec<String> + Send + 'static,
    ) -> tokio::task::JoinHandle<Request> {
        tokio::spawn(async move {
            let (r, mut w) = tokio::io::split(server);
            let mut r = BufReader::new(r);
            let mut line = String::new();
            r.read_line(&mut line).await.unwrap();
            assert!(line.ends_with('\n'), "requests are newline-delimited");
            let req: Request = serde_json::from_str(&line).unwrap();
            for out in replies(&req) {
                w.write_all(out.as_bytes()).await.unwrap();
                w.write_all(b"\n").await.unwrap();
            }
            w.flush().await.unwrap();
            req
        })
    }

    #[tokio::test]
    async fn call_sends_jsonrpc_request_and_decodes_result() {
        let (a, b) = tokio::io::duplex(4096);
        let srv = fake_daemon(b, |req| {
            vec![Response::ok(req.id.clone().unwrap(), json!({"tunnels": []})).to_line()]
        });
        let mut c = Client::new(a);
        let out: crate::protocol::TunnelList = c
            .call(crate::protocol::method::TUNNEL_LIST, json!({}))
            .await
            .unwrap();
        assert!(out.tunnels.is_empty());
        let req = srv.await.unwrap();
        assert_eq!(req.jsonrpc, JSONRPC);
        assert_eq!(req.method, "tunnel.list");
        assert_eq!(req.id, Some(json!(1)));
        assert_eq!(req.params, json!({}));
    }

    #[tokio::test]
    async fn call_ids_increase_per_request() {
        let (a, b) = tokio::io::duplex(4096);
        let srv = tokio::spawn(async move {
            let (r, mut w) = tokio::io::split(b);
            let mut r = BufReader::new(r);
            let mut ids = Vec::new();
            for _ in 0..3 {
                let mut line = String::new();
                r.read_line(&mut line).await.unwrap();
                let req: Request = serde_json::from_str(&line).unwrap();
                let id = req.id.unwrap();
                ids.push(id.clone());
                w.write_all(Response::ok(id, Value::Null).to_line().as_bytes())
                    .await
                    .unwrap();
                w.write_all(b"\n").await.unwrap();
            }
            ids
        });
        let mut c = Client::new(a);
        for _ in 0..3 {
            let _: Value = c.call("daemon.status", Value::Null).await.unwrap();
        }
        assert_eq!(srv.await.unwrap(), vec![json!(1), json!(2), json!(3)]);
    }

    #[tokio::test]
    async fn call_skips_replies_for_other_ids() {
        let (a, b) = tokio::io::duplex(4096);
        let _srv = fake_daemon(b, |req| {
            vec![
                Response::ok(json!(999), json!("stale")).to_line(),
                Response::ok(req.id.clone().unwrap(), json!("mine")).to_line(),
            ]
        });
        let mut c = Client::new(a);
        let out: String = c.call("daemon.status", Value::Null).await.unwrap();
        assert_eq!(out, "mine");
    }

    #[tokio::test]
    async fn call_surfaces_rpc_errors_with_code() {
        let (a, b) = tokio::io::duplex(4096);
        let _srv = fake_daemon(b, |req| {
            vec![
                Response::err(
                    req.id.clone().unwrap(),
                    RpcError {
                        code: code::VAULT_LOCKED,
                        message: "vault is locked".into(),
                        data: None,
                    },
                )
                .to_line(),
            ]
        });
        let mut c = Client::new(a);
        let err = c
            .call::<Value>("vault.list", Value::Null)
            .await
            .unwrap_err();
        assert_eq!(err.rpc_code(), Some(code::VAULT_LOCKED));
        assert_eq!(err.to_string(), "vault is locked");
    }

    #[tokio::test]
    async fn call_reports_closed_connection_and_garbage() {
        let (a, b) = tokio::io::duplex(4096);
        let _srv = fake_daemon(b, |_| Vec::new()); // reply nothing, then drop
        let mut c = Client::new(a);
        let err = c
            .call::<Value>("daemon.status", Value::Null)
            .await
            .unwrap_err();
        assert!(
            matches!(err, ClientError::Protocol(ref m) if m.contains("closed")),
            "{err}"
        );
        assert_eq!(err.rpc_code(), None);

        let (a, b) = tokio::io::duplex(4096);
        let _srv = fake_daemon(b, |_| vec!["not json".into()]);
        let mut c = Client::new(a);
        let err = c
            .call::<Value>("daemon.status", Value::Null)
            .await
            .unwrap_err();
        assert!(
            matches!(err, ClientError::Protocol(ref m) if m.starts_with("bad response")),
            "{err}"
        );
    }

    #[tokio::test]
    async fn call_reports_result_type_mismatch() {
        let (a, b) = tokio::io::duplex(4096);
        let _srv = fake_daemon(b, |req| {
            vec![Response::ok(req.id.clone().unwrap(), json!("a string")).to_line()]
        });
        let mut c = Client::new(a);
        let err = c
            .call::<u64>("daemon.status", Value::Null)
            .await
            .unwrap_err();
        assert!(
            matches!(err, ClientError::Protocol(ref m) if m.starts_with("unexpected result")),
            "{err}"
        );
    }

    trait ToLine {
        fn to_line(&self) -> String;
    }
    impl ToLine for Response {
        fn to_line(&self) -> String {
            serde_json::to_string(self).unwrap()
        }
    }
}

#[cfg(test)]
mod helper_tests {
    use super::*;
    use crate::protocol::LeaseParams;

    #[test]
    fn params_null_is_treated_as_empty_object() {
        #[derive(serde::Deserialize)]
        struct Empty {}
        assert!(params::<Empty>(Value::Null).is_ok());
    }

    #[test]
    fn params_decodes_valid_object() {
        let p: LeaseParams = params(json!({"lease_id": 7})).unwrap();
        assert_eq!(p.lease_id, 7);
    }

    #[test]
    fn params_missing_field_is_invalid_params() {
        let e = params::<LeaseParams>(Value::Null).unwrap_err();
        assert_eq!(e.code, code::INVALID_PARAMS);
        assert!(e.message.contains("lease_id"), "{}", e.message);
    }

    #[test]
    fn params_wrong_type_is_invalid_params() {
        let e = params::<LeaseParams>(json!({"lease_id": "x"})).unwrap_err();
        assert_eq!(e.code, code::INVALID_PARAMS);
    }

    #[test]
    fn to_value_ok_serializes() {
        let v = to_value(Ok(LeaseParams { lease_id: 3 })).unwrap();
        assert_eq!(v, json!({"lease_id": 3}));
    }

    #[test]
    fn to_value_err_maps_error_code() {
        let e =
            to_value::<LeaseParams>(Err(crate::Error::InvalidParams("bad".into()))).unwrap_err();
        assert_eq!(e.code, code::INVALID_PARAMS);
    }
}
