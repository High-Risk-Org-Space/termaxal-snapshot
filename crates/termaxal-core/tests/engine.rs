//! End-to-end tests against an in-process russh SSH server: host-key
//! policy, auth, forwarding, leases, port fallback, ProxyJump and IPC.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use base64ct::{Base64, Encoding};
use russh::keys::{Algorithm, PrivateKey, PublicKey, ssh_key::LineEnding};
use russh::server::{self, Auth, Msg, Session as ServerSession, VerifiedPublicKey};
use russh::{Channel, server::ChannelOpenHandle};
use serde_json::json;
use termaxal_core::error::code;
use termaxal_core::ipc::{Client, Dispatcher};
use termaxal_core::protocol::{
    SftpListParams, SftpMkdirParams, SftpReadParams, SftpRemoveParams, SftpWriteParams,
    ShellKillParams, ShellOpenParams, ShellResizeParams, ShellStreamParams, ShellStreamResult,
    TunnelKind, TunnelList, TunnelUpParams, TunnelUpResult, VaultApplyPresetParams, VaultData,
    VaultHost, VaultPassphraseParams, VaultPreset, VaultPresetForward, VaultSetCredentialParams,
    VaultStatus, method,
};
use termaxal_core::{Engine, EngineConfig, Error};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

// ---------- in-process SSH server ----------

enum ChannelKind {
    Sftp,
    Shell(Option<String>),
}

#[derive(Clone)]
struct TestServer {
    authorized: PublicKey,
    pending_channels: Arc<
        std::sync::Mutex<
            std::collections::HashMap<russh::ChannelId, tokio::sync::oneshot::Sender<ChannelKind>>,
        >,
    >,
}

impl server::Handler for TestServer {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        _user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        if key.public_key.key_data() == self.authorized.key_data() {
            Ok(Auth::Accept)
        } else {
            Ok(Auth::reject())
        }
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host: &str,
        port: u32,
        _oa: &str,
        _op: u32,
        reply: ChannelOpenHandle,
        _session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let Ok(mut tcp) = TcpStream::connect((host, port as u16)).await else {
            reply.reject(russh::ChannelOpenFailure::ConnectFailed).await;
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            let mut ch = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut ch, &mut tcp).await;
        });
        Ok(())
    }

    async fn tcpip_forward(
        &mut self,
        address: &str,
        port: &mut u32,
        session: &mut ServerSession,
    ) -> Result<bool, Self::Error> {
        let bind_host = if address.is_empty() || address == "localhost" {
            "127.0.0.1"
        } else {
            address
        };
        let Ok(listener) = TcpListener::bind((bind_host, *port as u16)).await else {
            return Ok(false);
        };
        let actual_port = listener.local_addr().unwrap().port() as u32;
        *port = actual_port;
        let handle = session.handle();
        let connected_addr = address.to_string();
        tokio::spawn(async move {
            while let Ok((mut tcp, peer)) = listener.accept().await {
                let h = handle.clone();
                let addr = connected_addr.clone();
                tokio::spawn(async move {
                    if let Ok(ch) = h
                        .channel_open_forwarded_tcpip(
                            addr,
                            actual_port,
                            peer.ip().to_string(),
                            peer.port() as u32,
                        )
                        .await
                    {
                        let mut s = ch.into_stream();
                        let _ = tokio::io::copy_bidirectional(&mut s, &mut tcp).await;
                    }
                });
            }
        });
        Ok(true)
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let (tx, rx) = tokio::sync::oneshot::channel::<ChannelKind>();
        self.pending_channels
            .lock()
            .unwrap()
            .insert(channel.id(), tx);
        reply.accept().await;
        tokio::spawn(async move {
            let Ok(kind) = rx.await else {
                return;
            };
            match kind {
                ChannelKind::Sftp => {
                    let sftp_handler = MockSftp::default();
                    russh_sftp::server::run(channel.into_stream(), sftp_handler).await;
                }
                ChannelKind::Shell(_cmd) => {
                    let mut stream = channel.into_stream();
                    let _ = stream.write_all(b"Welcome to Termaxal Shell!\r\n$ ").await;
                    let mut buf = [0u8; 1024];
                    loop {
                        let n = match stream.read(&mut buf).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => n,
                        };
                        if stream.write_all(&buf[..n]).await.is_err() {
                            break;
                        }
                        if &buf[..n] == b"exit\n"
                            || &buf[..n] == b"exit\r"
                            || &buf[..n] == b"exit\r\n"
                        {
                            break;
                        }
                    }
                }
            }
        });
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: russh::ChannelId,
        _term: &str,
        _col_width: u32,
        _row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        _modes: &[(russh::Pty, u32)],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let _ = session.channel_success(channel);
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: russh::ChannelId,
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        if let Some(tx) = self.pending_channels.lock().unwrap().remove(&channel) {
            let _ = tx.send(ChannelKind::Shell(None));
        }
        let _ = session.channel_success(channel);
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: russh::ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let cmd = String::from_utf8_lossy(data).to_string();
        if let Some(tx) = self.pending_channels.lock().unwrap().remove(&channel) {
            let _ = tx.send(ChannelKind::Shell(Some(cmd)));
        }
        let _ = session.channel_success(channel);
        Ok(())
    }

    async fn subsystem_request(
        &mut self,
        channel: russh::ChannelId,
        _name: &str,
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        if let Some(tx) = self.pending_channels.lock().unwrap().remove(&channel) {
            let _ = tx.send(ChannelKind::Sftp);
        }
        let _ = session.channel_success(channel);
        Ok(())
    }
}

#[derive(Default)]
struct MockSftp {
    files: Arc<std::sync::Mutex<std::collections::HashMap<String, Vec<u8>>>>,
    opened_dir: bool,
}

impl russh_sftp::server::Handler for MockSftp {
    type Error = russh_sftp::server::StatusReply;

    fn unimplemented(&self) -> Self::Error {
        russh_sftp::server::StatusReply::new(russh_sftp::protocol::StatusCode::OpUnsupported)
    }

    async fn realpath(
        &mut self,
        id: u32,
        path: String,
    ) -> Result<russh_sftp::protocol::Name, Self::Error> {
        let p = if path == "." || path.is_empty() {
            "/workspace/mock".to_string()
        } else {
            path
        };
        Ok(russh_sftp::protocol::Name {
            id,
            files: vec![russh_sftp::protocol::File::dummy(p)],
        })
    }

    async fn opendir(
        &mut self,
        id: u32,
        _path: String,
    ) -> Result<russh_sftp::protocol::Handle, Self::Error> {
        self.opened_dir = false;
        Ok(russh_sftp::protocol::Handle {
            id,
            handle: "dir-handle".into(),
        })
    }

    async fn readdir(
        &mut self,
        id: u32,
        _handle: String,
    ) -> Result<russh_sftp::protocol::Name, Self::Error> {
        if !self.opened_dir {
            self.opened_dir = true;
            Ok(russh_sftp::protocol::Name {
                id,
                files: vec![
                    russh_sftp::protocol::File::dummy("file1.txt"),
                    russh_sftp::protocol::File::dummy("folder1"),
                ],
            })
        } else {
            Err(russh_sftp::server::StatusReply::new(
                russh_sftp::protocol::StatusCode::Eof,
            ))
        }
    }

    async fn open(
        &mut self,
        id: u32,
        filename: String,
        _pflags: russh_sftp::protocol::OpenFlags,
        _attrs: russh_sftp::protocol::FileAttributes,
    ) -> Result<russh_sftp::protocol::Handle, Self::Error> {
        Ok(russh_sftp::protocol::Handle {
            id,
            handle: filename,
        })
    }

    async fn read(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        len: u32,
    ) -> Result<russh_sftp::protocol::Data, Self::Error> {
        let lock = self.files.lock().unwrap();
        let content = lock
            .get(&handle)
            .cloned()
            .unwrap_or_else(|| b"mock sftp content".to_vec());
        let start = (offset as usize).min(content.len());
        let end = (start + len as usize).min(content.len());
        if start >= content.len() {
            Err(russh_sftp::server::StatusReply::new(
                russh_sftp::protocol::StatusCode::Eof,
            ))
        } else {
            Ok(russh_sftp::protocol::Data {
                id,
                data: content[start..end].to_vec(),
            })
        }
    }

    async fn write(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        let mut lock = self.files.lock().unwrap();
        let buf = lock.entry(handle).or_default();
        let off = offset as usize;
        if off > buf.len() {
            buf.resize(off, 0);
        }
        buf.splice(
            off..off + (buf.len() - off).min(data.len()),
            data.iter().copied(),
        );
        if off + data.len() > buf.len() {
            buf.extend_from_slice(&data[(buf.len() - off)..]);
        }
        Ok(russh_sftp::protocol::Status {
            id,
            status_code: russh_sftp::protocol::StatusCode::Ok,
            error_message: "OK".into(),
            language_tag: "en".into(),
        })
    }

    async fn mkdir(
        &mut self,
        id: u32,
        _path: String,
        _attrs: russh_sftp::protocol::FileAttributes,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        Ok(russh_sftp::protocol::Status {
            id,
            status_code: russh_sftp::protocol::StatusCode::Ok,
            error_message: "OK".into(),
            language_tag: "en".into(),
        })
    }

    async fn remove(
        &mut self,
        id: u32,
        handle: String,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        self.files.lock().unwrap().remove(&handle);
        Ok(russh_sftp::protocol::Status {
            id,
            status_code: russh_sftp::protocol::StatusCode::Ok,
            error_message: "OK".into(),
            language_tag: "en".into(),
        })
    }

    async fn rmdir(
        &mut self,
        id: u32,
        _path: String,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        Ok(russh_sftp::protocol::Status {
            id,
            status_code: russh_sftp::protocol::StatusCode::Ok,
            error_message: "OK".into(),
            language_tag: "en".into(),
        })
    }

    async fn close(
        &mut self,
        id: u32,
        _handle: String,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        Ok(russh_sftp::protocol::Status {
            id,
            status_code: russh_sftp::protocol::StatusCode::Ok,
            error_message: "OK".into(),
            language_tag: "en".into(),
        })
    }
}

struct SshServer {
    port: u16,
    host_key: PublicKey,
}

async fn start_ssh_server(authorized: PublicKey) -> SshServer {
    let key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let host_key = key.public_key().clone();
    let config = Arc::new(server::Config {
        keys: vec![key],
        auth_rejection_time: Duration::from_millis(10),
        auth_rejection_time_initial: Some(Duration::ZERO),
        ..Default::default()
    });
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let handler = TestServer {
        authorized,
        pending_channels: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
    };
    tokio::spawn(async move {
        loop {
            let (sock, _) = listener.accept().await.unwrap();
            let (cfg, h) = (config.clone(), handler.clone());
            tokio::spawn(async move {
                if let Ok(session) = server::run_stream(cfg, sock, h).await {
                    let _ = session.await;
                }
            });
        }
    });
    SshServer { port, host_key }
}

/// Echo server standing in for "a database on the remote box".
async fn start_echo() -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let (mut s, _) = l.accept().await.unwrap();
            tokio::spawn(async move {
                let (mut r, mut w) = s.split();
                let _ = tokio::io::copy(&mut r, &mut w).await;
            });
        }
    });
    port
}

// ---------- fixtures ----------

struct Fixture {
    _dir: tempfile::TempDir,
    key_path: PathBuf,
    known_hosts: PathBuf,
    user_key: PrivateKey,
    dir: PathBuf,
}

fn fixture() -> Fixture {
    let _ = tracing_subscriber::fmt()
        .with_test_writer()
        .with_env_filter("termaxal_core=debug")
        .try_init();
    let dir = tempfile::tempdir().unwrap();
    let user_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let key_path = dir.path().join("id_test");
    user_key
        .write_openssh_file(&key_path, LineEnding::LF)
        .unwrap();
    Fixture {
        key_path,
        known_hosts: dir.path().join("known_hosts"),
        user_key,
        dir: dir.path().to_path_buf(),
        _dir: dir,
    }
}

fn engine_cfg(f: &Fixture, ssh_config: Option<PathBuf>) -> EngineConfig {
    EngineConfig {
        ssh_config,
        known_hosts: f.known_hosts.clone(),
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(5),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_millis(50),
    }
}

fn up(host: String, remote_port: u16, f: &Fixture) -> TunnelUpParams {
    TunnelUpParams {
        kind: TunnelKind::Local,
        host,
        remote_host: "127.0.0.1".into(),
        remote_port,
        local_port: None,
        bind: "127.0.0.1".into(),
        strict_port: false,
        persist: false,
        identity: Some(f.key_path.display().to_string()),
        trust_host_key: None,
        key_passphrase: None,
    }
}

fn fp(k: &PublicKey) -> String {
    termaxal_core::ssh::fingerprint(k)
}

fn trust(f: &Fixture, port: u16, k: &PublicKey) {
    russh::keys::known_hosts::learn_known_hosts_path("127.0.0.1", port, k, &f.known_hosts).unwrap();
}

async fn roundtrip(port: u16, msg: &[u8]) -> Vec<u8> {
    let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    s.write_all(msg).await.unwrap();
    let mut buf = vec![0u8; msg.len()];
    tokio::time::timeout(Duration::from_secs(5), s.read_exact(&mut buf))
        .await
        .expect("echo timed out")
        .unwrap();
    buf
}

// ---------- tests ----------

#[tokio::test]
async fn unknown_host_key_requires_explicit_trust() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    let echo = start_echo().await;
    let engine = Engine::new(engine_cfg(&f, None));
    let host = format!("me@127.0.0.1:{}", srv.port);

    let err = engine
        .tunnel_up(up(host.clone(), echo, &f), Some(1))
        .await
        .unwrap_err();
    match &err {
        Error::HostKeyUnknown { fingerprint, .. } => assert_eq!(fingerprint, &fp(&srv.host_key)),
        e => panic!("expected HostKeyUnknown, got {e}"),
    }
    assert_eq!(err.code(), code::HOST_KEY_UNKNOWN);

    // A wrong fingerprint is not accepted.
    let mut p = up(host.clone(), echo, &f);
    p.trust_host_key = Some("SHA256:nope".into());
    assert!(matches!(
        engine.tunnel_up(p, Some(1)).await,
        Err(Error::HostKeyUnknown { .. })
    ));

    let mut p = up(host.clone(), echo, &f);
    p.trust_host_key = Some(fp(&srv.host_key));
    engine.tunnel_up(p, Some(1)).await.unwrap();
    let kh = std::fs::read_to_string(&f.known_hosts).unwrap();
    assert!(
        kh.contains(&format!("[127.0.0.1]:{}", srv.port)),
        "known_hosts: {kh}"
    );
    engine.shutdown().await;
}

#[tokio::test]
async fn changed_host_key_is_refused_even_with_trust() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    let other = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    trust(&f, srv.port, other.public_key()); // stale entry, same algorithm
    let engine = Engine::new(engine_cfg(&f, None));
    let mut p = up(format!("me@127.0.0.1:{}", srv.port), 1, &f);
    p.trust_host_key = Some(fp(&srv.host_key));
    let err = engine.tunnel_up(p, None).await.unwrap_err();
    assert!(matches!(err, Error::HostKeyChanged { .. }), "{err}");
}

#[tokio::test]
async fn wrong_key_fails_auth() {
    let f = fixture();
    let stranger = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let srv = start_ssh_server(stranger.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let engine = Engine::new(engine_cfg(&f, None));
    let err = engine
        .tunnel_up(up(format!("me@127.0.0.1:{}", srv.port), 1, &f), None)
        .await
        .unwrap_err();
    match err {
        Error::AuthFailed { tried, .. } => assert!(tried[0].contains("id_test"), "{tried:?}"),
        e => panic!("expected AuthFailed, got {e}"),
    }
}

#[tokio::test]
async fn forwards_traffic_shares_listener_and_counts_bytes() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let echo = start_echo().await;
    let engine = Engine::new(engine_cfg(&f, None));
    let host = format!("me@127.0.0.1:{}", srv.port);

    let a = engine
        .tunnel_up(up(host.clone(), echo, &f), Some(1))
        .await
        .unwrap();
    assert!(a.created);
    let port = a.tunnel.local_port;
    assert_eq!(roundtrip(port, b"hello termaxal").await, b"hello termaxal");

    // Large payload exercises flow control / window adjustments.
    let big: Vec<u8> = (0..2_000_000u32).map(|i| (i % 251) as u8).collect();
    assert_eq!(roundtrip(port, &big).await, big);

    // Identical request from another client reuses the listener.
    let b = engine
        .tunnel_up(up(host.clone(), echo, &f), Some(2))
        .await
        .unwrap();
    assert!(!b.created);
    assert_eq!(b.tunnel.id, a.tunnel.id);
    assert_eq!(b.tunnel.leases, 2);

    tokio::time::sleep(Duration::from_millis(100)).await;
    let t = &engine.tunnel_list()[0];
    assert_eq!(t.total_connections, 2);
    assert_eq!(t.bytes_up, 14 + big.len() as u64);
    assert_eq!(t.bytes_down, t.bytes_up);
    assert_eq!(t.active_connections, 0);

    // Refcounting: first release keeps it, last release closes it.
    assert!(!engine.tunnel_release(a.lease_id).unwrap().tunnel_closed);
    assert!(engine.tunnel_release(b.lease_id).unwrap().tunnel_closed);
    assert!(engine.tunnel_list().is_empty());
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(
        TcpStream::connect(("127.0.0.1", port)).await.is_err(),
        "listener should be gone"
    );

    // Idle session GC disconnects the now-unused SSH session.
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(engine.status("x".into()).await.sessions.is_empty());
}

#[tokio::test]
async fn busy_local_port_falls_back_unless_strict() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let echo = start_echo().await;
    let engine = Engine::new(engine_cfg(&f, None));
    let squatter = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let busy = squatter.local_addr().unwrap().port();
    let host = format!("me@127.0.0.1:{}", srv.port);

    let mut p = up(host.clone(), echo, &f);
    p.local_port = Some(busy);
    p.strict_port = true;
    let err = engine.tunnel_up(p.clone(), None).await.unwrap_err();
    assert!(matches!(err, Error::PortInUse { .. }), "{err}");

    p.strict_port = false;
    let r = engine.tunnel_up(p.clone(), None).await.unwrap();
    assert!(r.tunnel.port_reassigned);
    assert_ne!(r.tunnel.local_port, busy);
    assert_eq!(roundtrip(r.tunnel.local_port, b"ok").await, b"ok");

    // A second non-strict request for the same originally requested port
    // reuses the reassigned tunnel instead of opening another one.
    let r2 = engine.tunnel_up(p, None).await.unwrap();
    assert!(!r2.created);
    assert_eq!(r2.tunnel.id, r.tunnel.id);
    assert_eq!(r2.tunnel.local_port, r.tunnel.local_port);
    engine.shutdown().await;
}

#[tokio::test]
async fn proxy_jump_via_ssh_config() {
    let f = fixture();
    let jump = start_ssh_server(f.user_key.public_key().clone()).await;
    let target = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, jump.port, &jump.host_key);
    trust(&f, target.port, &target.host_key);
    let echo = start_echo().await;
    let cfg_path = f.dir.join("ssh_config");
    std::fs::write(
        &cfg_path,
        format!(
            "Host bastion\n  HostName 127.0.0.1\n  Port {}\n  User j\n  IdentityFile {k}\n\
             Host inner\n  HostName 127.0.0.1\n  Port {}\n  User i\n  IdentityFile {k}\n  ProxyJump bastion\n",
            jump.port,
            target.port,
            k = f.key_path.display()
        ),
    )
    .unwrap();
    let engine = Engine::new(engine_cfg(&f, Some(cfg_path)));
    let mut p = up("inner".into(), echo, &f);
    p.identity = None; // keys come from ssh_config
    let r = engine.tunnel_up(p, None).await.unwrap();
    assert_eq!(r.tunnel.host, format!("i@127.0.0.1:{}", target.port));
    assert_eq!(
        roundtrip(r.tunnel.local_port, b"via bastion").await,
        b"via bastion"
    );
    let sessions = engine.status("x".into()).await.sessions;
    assert_eq!(sessions.len(), 2, "{sessions:?}");
    engine.shutdown().await;
}

#[tokio::test]
async fn ipc_leases_die_with_the_connection() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let echo = start_echo().await;
    let engine = Engine::new(engine_cfg(&f, None));
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: "test".into(),
        shutdown: Arc::new(tokio::sync::Notify::new()),
    });
    let connect = |d: Arc<Dispatcher>| {
        let (a, b) = tokio::io::duplex(1 << 16);
        tokio::spawn(d.serve_connection(b));
        Client::new(a)
    };
    let host = format!("me@127.0.0.1:{}", srv.port);

    let mut scoped = connect(dispatcher.clone());
    let r: TunnelUpResult = scoped
        .call(method::TUNNEL_UP, up(host.clone(), echo, &f))
        .await
        .unwrap();

    let mut persistent = connect(dispatcher.clone());
    let mut p = up(host.clone(), echo, &f);
    p.persist = true;
    let r2: TunnelUpResult = persistent.call(method::TUNNEL_UP, p).await.unwrap();
    assert_eq!(r2.tunnel.id, r.tunnel.id);
    drop(persistent); // persistent lease survives its creator

    drop(scoped); // scoped lease is released on disconnect
    tokio::time::sleep(Duration::from_millis(100)).await;
    let mut admin = connect(dispatcher.clone());
    let l: TunnelList = admin.call(method::TUNNEL_LIST, json!({})).await.unwrap();
    assert_eq!(l.tunnels.len(), 1);
    assert_eq!(
        (l.tunnels[0].leases, l.tunnels[0].persistent_leases),
        (1, 1)
    );

    // Errors carry stable codes; unknown methods are rejected.
    let e = admin
        .call::<serde_json::Value>("nope", json!({}))
        .await
        .unwrap_err();
    assert_eq!(e.rpc_code(), Some(code::METHOD_NOT_FOUND));
    let e = admin
        .call::<serde_json::Value>(method::TUNNEL_RELEASE, json!({"lease_id": 999}))
        .await
        .unwrap_err();
    assert_eq!(e.rpc_code(), Some(code::NOT_FOUND));

    let _: serde_json::Value = admin
        .call(method::TUNNEL_DOWN, json!({"id": r.tunnel.id}))
        .await
        .unwrap();
    let l: TunnelList = admin.call(method::TUNNEL_LIST, json!({})).await.unwrap();
    assert!(l.tunnels.is_empty());
}

#[tokio::test]
async fn socks5_dynamic_proxy_and_remote_forward() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let echo = start_echo().await;
    let engine = Engine::new(engine_cfg(&f, None));
    let host = format!("me@127.0.0.1:{}", srv.port);

    // 1. Dynamic SOCKS5 (-D) proxy
    let mut socks_p = up(host.clone(), 0, &f);
    socks_p.kind = TunnelKind::Dynamic;
    let socks = engine.tunnel_up(socks_p, Some(1)).await.unwrap();
    assert_eq!(socks.tunnel.kind, TunnelKind::Dynamic);

    // Connect through SOCKS5 using domain ATYP (0x03) -> "127.0.0.1":echo
    let mut s = TcpStream::connect(("127.0.0.1", socks.tunnel.local_port))
        .await
        .unwrap();
    s.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
    let mut reply = [0u8; 2];
    s.read_exact(&mut reply).await.unwrap();
    assert_eq!(reply, [0x05, 0x00]);

    let domain = b"127.0.0.1";
    let mut req = vec![0x05, 0x01, 0x00, 0x03, domain.len() as u8];
    req.extend_from_slice(domain);
    req.extend_from_slice(&echo.to_be_bytes());
    s.write_all(&req).await.unwrap();
    let mut rep = [0u8; 10];
    s.read_exact(&mut rep).await.unwrap();
    assert_eq!(rep[..2], [0x05, 0x00]);

    s.write_all(b"via socks5").await.unwrap();
    let mut echoed = [0u8; 10];
    s.read_exact(&mut echoed).await.unwrap();
    assert_eq!(&echoed, b"via socks5");
    drop(s);

    // 2. Remote port forward (-R): expose local `echo` on a server-allocated port
    let mut rem_p = up(host.clone(), 0, &f);
    rem_p.kind = TunnelKind::Remote;
    rem_p.remote_host = "127.0.0.1".into();
    rem_p.local_port = Some(echo);
    let rem = engine.tunnel_up(rem_p, Some(1)).await.unwrap();
    assert_eq!(rem.tunnel.kind, TunnelKind::Remote);
    assert_ne!(rem.tunnel.remote_port, 0);
    assert_eq!(
        roundtrip(rem.tunnel.remote_port, b"reverse tunnel").await,
        b"reverse tunnel"
    );

    engine.shutdown().await;
}

#[tokio::test]
async fn sftp_operations() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let engine = Engine::new(engine_cfg(&f, None));
    let host = format!("me@127.0.0.1:{}", srv.port);

    // 1. List files in directory
    let list_res = engine
        .sftp_list(SftpListParams {
            host: host.clone(),
            path: ".".into(),
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    assert_eq!(list_res.canonical_path, "/workspace/mock");
    assert_eq!(list_res.entries.len(), 2);
    assert_eq!(list_res.entries[0].name, "file1.txt");
    assert_eq!(list_res.entries[1].name, "folder1");

    // 2. Write file
    let write_res = engine
        .sftp_write(SftpWriteParams {
            host: host.clone(),
            path: "test_upload.txt".into(),
            data_base64: Base64::encode_string(b"hello sftp world!"),
            offset: 0,
            truncate: true,
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    assert_eq!(write_res.bytes_written, 17);

    // 3. Read back file
    let read_res = engine
        .sftp_read(SftpReadParams {
            host: host.clone(),
            path: "test_upload.txt".into(),
            offset: 0,
            length: 1024,
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    let content = Base64::decode_vec(&read_res.data_base64).unwrap();
    assert_eq!(&content, b"hello sftp world!");

    // 4. Mkdir
    engine
        .sftp_mkdir(SftpMkdirParams {
            host: host.clone(),
            path: "subfolder".into(),
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
            parents: false,
        })
        .await
        .unwrap();

    // 5. Remove
    engine
        .sftp_remove(SftpRemoveParams {
            host: host.clone(),
            path: "test_upload.txt".into(),
            is_dir: false,
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
            recursive: false,
        })
        .await
        .unwrap();

    engine.shutdown().await;
}

#[tokio::test]
async fn persistent_shell_and_stream() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let engine = Engine::new(engine_cfg(&f, None));
    let host = format!("me@127.0.0.1:{}", srv.port);

    // 1. Open shell session
    let open_res = engine
        .shell_open(ShellOpenParams {
            host: host.clone(),
            term: "xterm-256color".into(),
            cols: 80,
            rows: 24,
            command: None,
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    assert_eq!(open_res.cols, 80);
    assert_eq!(open_res.rows, 24);
    let shell_id = open_res.shell_id;

    // 2. Check shell listing
    let list = engine.shell_list().await;
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].id, shell_id);
    assert!(list[0].alive);

    // 3. Connect via IPC socket dispatcher and stream
    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: "test.sock".into(),
        shutdown: Arc::new(tokio::sync::Notify::new()),
    });
    tokio::spawn(dispatcher.serve_connection(server_io));

    let mut client = Client::new(client_io);
    let stream_res: ShellStreamResult = client
        .call(
            method::SHELL_STREAM,
            ShellStreamParams {
                shell_id,
                replay: true,
                size_events: false,
            },
        )
        .await
        .unwrap();
    assert!(stream_res.connected);

    let (mut client_r, mut client_w) = client.into_parts();

    // Verify welcome banner received
    let mut banner_buf = vec![0u8; 30];
    client_r.read_exact(&mut banner_buf).await.unwrap();
    assert!(String::from_utf8_lossy(&banner_buf).contains("Welcome to Termaxal"));

    // Send command/text into shell
    client_w.write_all(b"echo 123\n").await.unwrap();
    client_w.flush().await.unwrap();

    // Verify echo back received
    let mut echo_buf = vec![0u8; 9];
    client_r.read_exact(&mut echo_buf).await.unwrap();
    assert_eq!(&echo_buf, b"echo 123\n");

    // 4. Detach client: drop client stream
    drop(client_r);
    drop(client_w);

    // Wait a brief moment and verify shell session is STILL alive in daemon!
    tokio::time::sleep(Duration::from_millis(50)).await;
    let list_after = engine.shell_list().await;
    assert!(list_after[0].alive);

    // 5. Test resize and kill
    engine
        .shell_resize(ShellResizeParams {
            shell_id,
            cols: 120,
            rows: 40,
        })
        .await
        .unwrap();

    let list_resized = engine.shell_list().await;
    assert_eq!(list_resized[0].cols, 120);
    assert_eq!(list_resized[0].rows, 40);

    engine
        .shell_kill(ShellKillParams { shell_id })
        .await
        .unwrap();

    engine.shutdown().await;
}

/// Every key a terminal can send (control characters, Enter as CR, ESC
/// sequences with modifiers, UTF-8, every raw byte) reaches the SSH channel
/// unchanged through the daemon's shell stream, and the echo comes back intact.
#[tokio::test]
async fn shell_stream_is_byte_transparent() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let engine = Engine::new(engine_cfg(&f, None));
    let shell_id = engine
        .shell_open(ShellOpenParams {
            host: format!("me@127.0.0.1:{}", srv.port),
            term: "xterm-256color".into(),
            cols: 80,
            rows: 24,
            command: None,
            identity: Some(f.key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap()
        .shell_id;

    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: "test.sock".into(),
        shutdown: Arc::new(tokio::sync::Notify::new()),
    });
    tokio::spawn(dispatcher.serve_connection(server_io));
    let mut client = Client::new(client_io);
    let _: ShellStreamResult = client
        .call(
            method::SHELL_STREAM,
            ShellStreamParams {
                shell_id,
                replay: true,
                size_events: false,
            },
        )
        .await
        .unwrap();
    let (mut client_r, mut client_w) = client.into_parts();

    let banner = b"Welcome to Termaxal Shell!\r\n$ ";
    let mut got = vec![0u8; banner.len()];
    client_r.read_exact(&mut got).await.unwrap();
    assert_eq!(&got, banner);

    let keys: &[&[u8]] = &[
        b"\r",
        b"\x03",
        b"\x04",
        b"\x1a",
        b"\x00",
        b"\x1b",
        b"\x1c",
        b"\x1d",
        b"\x1e",
        b"\x1f",
        b"\x7f",
        b"\x08",
        b"\t",
        b"\n",
        b"\x1b[A",
        b"\x1bOA",
        b"\x1b[1;5C",
        b"\x1b[1;3D",
        b"\x1b[3~",
        b"\x1b[5;2~",
        b"\x1bOP",
        b"\x1b[15~",
        b"\x1b[Z",
        b"\x1bb",
        b"\x1b\x7f",
        b"\x1b[200~pasted\rtext\x1b[201~",
        "é€🙂".as_bytes(),
    ];
    let mut sent: Vec<u8> = keys.concat();
    sent.extend(0u8..=255); // and every byte value, in one write
    for key in keys {
        client_w.write_all(key).await.unwrap();
        client_w.flush().await.unwrap();
    }
    client_w
        .write_all(&(0u8..=255).collect::<Vec<_>>())
        .await
        .unwrap();
    client_w.flush().await.unwrap();

    let mut echoed = vec![0u8; sent.len()];
    tokio::time::timeout(Duration::from_secs(10), client_r.read_exact(&mut echoed))
        .await
        .expect("echo timed out")
        .unwrap();
    assert_eq!(echoed, sent);

    engine
        .shell_kill(ShellKillParams { shell_id })
        .await
        .unwrap();
    engine.shutdown().await;
}

#[tokio::test]
async fn vault_ipc_flow() {
    let f = fixture();
    let srv = start_ssh_server(f.user_key.public_key().clone()).await;
    trust(&f, srv.port, &srv.host_key);
    let echo = start_echo().await;

    let vault_path = f.dir.join("test_vault.enc");
    let engine = Engine::with_vault(engine_cfg(&f, None), vault_path);

    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: "test.sock".into(),
        shutdown: Arc::new(tokio::sync::Notify::new()),
    });

    tokio::spawn(async move {
        dispatcher.serve_connection(server_io).await;
    });

    let mut client = Client::new(client_io);

    // 1. Initial vault status
    let s: VaultStatus = client.call(method::VAULT_STATUS, json!({})).await.unwrap();
    assert!(!s.initialized);
    assert!(!s.unlocked);

    // 2. Initialize vault
    let init_res: serde_json::Value = client
        .call(
            method::VAULT_INIT,
            VaultPassphraseParams {
                passphrase: "master-passphrase-123".into(),
            },
        )
        .await
        .unwrap();
    assert_eq!(init_res.get("initialized").unwrap().as_bool(), Some(true));

    let s2: VaultStatus = client.call(method::VAULT_STATUS, json!({})).await.unwrap();
    assert!(s2.initialized);
    assert!(s2.unlocked);

    // 3. Add host
    let host = VaultHost {
        alias: "bastion".into(),
        hostname: "127.0.0.1".into(),
        port: srv.port,
        user: Some("me".into()),
        identity_file: Some(f.key_path.to_str().unwrap().into()),
        tags: vec!["test".into(), "infra".into()],
    };
    let add_host_res: serde_json::Value = client.call(method::VAULT_ADD_HOST, &host).await.unwrap();
    assert_eq!(add_host_res.get("added").unwrap().as_bool(), Some(true));

    // 4. Add preset targeting the saved host alias
    let preset = VaultPreset {
        name: "dev-stack".into(),
        target: "bastion".into(),
        forwards: vec![VaultPresetForward::local(None, "localhost".into(), echo)],
    };
    let add_preset_res: serde_json::Value = client
        .call(method::VAULT_ADD_PRESET, &preset)
        .await
        .unwrap();
    assert_eq!(add_preset_res.get("added").unwrap().as_bool(), Some(true));

    // 5. Store credential
    let cred_res: serde_json::Value = client
        .call(
            method::VAULT_SET_CREDENTIAL,
            VaultSetCredentialParams {
                key: "db_pass".into(),
                value: "p@ssw0rd123".into(),
            },
        )
        .await
        .unwrap();
    assert_eq!(cred_res.get("saved").unwrap().as_bool(), Some(true));

    // 6. Lock the vault
    let lock_res: serde_json::Value = client.call(method::VAULT_LOCK, json!({})).await.unwrap();
    assert_eq!(lock_res.get("locked").unwrap().as_bool(), Some(true));

    // 7. Verify listing is forbidden when locked
    let list_err = client
        .call::<VaultData>(method::VAULT_LIST, json!({}))
        .await
        .unwrap_err();
    match list_err {
        termaxal_core::ipc::ClientError::Rpc(e) => {
            assert_eq!(e.code, code::VAULT_LOCKED);
        }
        _ => panic!("expected RpcError"),
    }

    // 8. Try unlocking with wrong passphrase
    let wrong_unlock_err = client
        .call::<VaultStatus>(
            method::VAULT_UNLOCK,
            VaultPassphraseParams {
                passphrase: "wrong-password".into(),
            },
        )
        .await
        .unwrap_err();
    match wrong_unlock_err {
        termaxal_core::ipc::ClientError::Rpc(e) => {
            assert_eq!(e.code, code::VAULT_AUTH_FAILED);
        }
        _ => panic!("expected RpcError"),
    }

    // 9. Unlock with correct passphrase
    let unlock_status: VaultStatus = client
        .call(
            method::VAULT_UNLOCK,
            VaultPassphraseParams {
                passphrase: "master-passphrase-123".into(),
            },
        )
        .await
        .unwrap();
    assert!(unlock_status.unlocked);
    assert_eq!(unlock_status.host_count, 1);
    assert_eq!(unlock_status.preset_count, 1);
    assert_eq!(unlock_status.credential_count, 1);

    // 10. List unlocked vault
    let list: VaultData = client.call(method::VAULT_LIST, json!({})).await.unwrap();
    assert_eq!(list.hosts.len(), 1);
    assert_eq!(list.hosts[0].alias, "bastion");
    assert_eq!(list.presets.len(), 1);
    assert_eq!(list.presets[0].name, "dev-stack");
    assert_eq!(list.credentials.get("db_pass").unwrap(), "p@ssw0rd123");

    // 11. Apply preset and verify tunnel is created and passes traffic!
    let apply_res: Vec<TunnelUpResult> = client
        .call(
            method::VAULT_APPLY_PRESET,
            VaultApplyPresetParams {
                name: "dev-stack".into(),
                persist: true,
            },
        )
        .await
        .unwrap();
    assert_eq!(apply_res.len(), 1);
    assert!(apply_res[0].created);
    let port = apply_res[0].tunnel.local_port;
    assert_eq!(roundtrip(port, b"vault test").await, b"vault test");

    engine.shutdown().await;
}

#[tokio::test]
async fn local_shell_and_handoff_flow() {
    let f = fixture();
    let engine = Engine::new(engine_cfg(&f, None));

    // 1. Open a local shell
    let open_res = engine
        .shell_open(ShellOpenParams {
            host: "local".into(),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: Some("echo 'termaxal-local-ok'".into()),
            identity: None,
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    assert_eq!(open_res.host, "local");
    let shell_id = open_res.shell_id;

    // 2. Query shell list
    let list = engine.shell_list().await;
    assert!(list.iter().any(|s| s.id == shell_id && s.host == "local"));

    // 3. Create handoff token and verify roundtrip
    let payload = termaxal_core::handoff::HandoffPayload::new(
        "local".into(),
        Some("htop".into()),
        Some("/tmp".into()),
        Some(shell_id),
        vec![],
    );
    // Keep the handoff signing key inside a temp dir, not ~/.config.
    termaxal_core::paths::set_dir_overrides(None, Some(tempfile::tempdir().unwrap().keep()));
    let uri = payload.to_uri().unwrap();
    assert!(uri.starts_with(termaxal_core::handoff::HANDOFF_SCHEME));

    let resolved = termaxal_core::handoff::HandoffPayload::decode(&uri, Some(60)).unwrap();
    assert_eq!(resolved.host, "local");
    assert_eq!(resolved.shell_id, Some(shell_id));
    assert_eq!(resolved.command.as_deref(), Some("htop"));
    assert_eq!(resolved.cwd.as_deref(), Some("/tmp"));

    // 4. Resize local shell
    engine
        .shell_resize(ShellResizeParams {
            shell_id,
            cols: 120,
            rows: 40,
        })
        .await
        .unwrap();

    // 5. Kill local shell
    engine
        .shell_kill(ShellKillParams { shell_id })
        .await
        .unwrap();

    engine.shutdown().await;
}
