// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

//! Comprehensive Live SSH Server, Honeypot Emulation, and Resilience Tests.
//!
//! Verifies end-to-end functionality against a live RFC-compliant SSH server,
//! validates detection and rejection of honeypots (HTTP, Slowloris, Garbage noise),
//! and tests graceful error recovery under abrupt connection drops and unreachable targets.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use base64ct::{Base64, Encoding};
use russh::keys::ssh_key::LineEnding;
use russh::keys::{Algorithm, PrivateKey, PublicKey};
use russh::server::{self, Auth, Msg, Session as ServerSession, VerifiedPublicKey};
use russh::{Channel, server::ChannelOpenHandle};
use tempfile::TempDir;
use termaxal_core::keymgr::{KeyGenParams, generate_key_pair};
use termaxal_core::probe::{ProbeScanParams, run_probe_scan};
use termaxal_core::protocol::{
    SftpListParams, SftpReadParams, SftpRemoveParams, SftpWriteParams, ShellOpenParams, TunnelKind,
    TunnelUpParams,
};
use termaxal_core::{Engine, EngineConfig};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, oneshot};

// ---------------------------------------------------------------------------
// 1. Live RFC-Compliant SSH Server Implementation
// ---------------------------------------------------------------------------

enum LiveChannelKind {
    Sftp,
    Shell(Option<String>),
}

#[derive(Clone)]
struct LiveTestHandler {
    authorized_keys: Arc<Mutex<Vec<PublicKey>>>,
    pending_channels:
        Arc<std::sync::Mutex<HashMap<russh::ChannelId, oneshot::Sender<LiveChannelKind>>>>,
    sftp_storage: Arc<std::sync::Mutex<HashMap<String, Vec<u8>>>>,
}

impl server::Handler for LiveTestHandler {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        _user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        let auth_list = self.authorized_keys.lock().await;
        for authed in auth_list.iter() {
            if key.public_key.key_data() == authed.key_data() {
                return Ok(Auth::Accept);
            }
        }
        Ok(Auth::reject())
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
        let target = format!("{}:{}", host, port);
        match TcpStream::connect(&target).await {
            Ok(mut tcp) => {
                reply.accept().await;
                tokio::spawn(async move {
                    let mut ch = channel.into_stream();
                    let _ = tokio::io::copy_bidirectional(&mut ch, &mut tcp).await;
                });
            }
            Err(_) => {
                reply.reject(russh::ChannelOpenFailure::ConnectFailed).await;
            }
        }
        Ok(())
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let (tx, rx) = oneshot::channel::<LiveChannelKind>();
        self.pending_channels
            .lock()
            .unwrap()
            .insert(channel.id(), tx);
        reply.accept().await;

        let sftp_files = self.sftp_storage.clone();
        tokio::spawn(async move {
            let Ok(kind) = rx.await else {
                return;
            };
            match kind {
                LiveChannelKind::Sftp => {
                    let sftp = LiveSftpHandler {
                        files: sftp_files,
                        opened_dir: false,
                    };
                    russh_sftp::server::run(channel.into_stream(), sftp).await;
                }
                LiveChannelKind::Shell(cmd) => {
                    let mut stream = channel.into_stream();
                    if let Some(c) = cmd {
                        let response = format!("executed: {}\r\n", c);
                        let _ = stream.write_all(response.as_bytes()).await;
                    } else {
                        let _ = stream
                            .write_all(b"Live Termaxal Interactive Shell\r\n$ ")
                            .await;
                        let mut buf = [0u8; 1024];
                        loop {
                            match stream.read(&mut buf).await {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    if stream.write_all(&buf[..n]).await.is_err() {
                                        break;
                                    }
                                }
                            }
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
        _col: u32,
        _row: u32,
        _pw: u32,
        _ph: u32,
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
            let _ = tx.send(LiveChannelKind::Shell(None));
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
            let _ = tx.send(LiveChannelKind::Shell(Some(cmd)));
        }
        let _ = session.channel_success(channel);
        Ok(())
    }

    async fn subsystem_request(
        &mut self,
        channel: russh::ChannelId,
        name: &str,
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        if name == "sftp"
            && let Some(tx) = self.pending_channels.lock().unwrap().remove(&channel)
        {
            let _ = tx.send(LiveChannelKind::Sftp);
        }
        let _ = session.channel_success(channel);
        Ok(())
    }
}

struct LiveSftpHandler {
    files: Arc<std::sync::Mutex<HashMap<String, Vec<u8>>>>,
    opened_dir: bool,
}

impl russh_sftp::server::Handler for LiveSftpHandler {
    type Error = russh_sftp::server::StatusReply;

    fn unimplemented(&self) -> Self::Error {
        russh_sftp::server::StatusReply::new(russh_sftp::protocol::StatusCode::OpUnsupported)
    }

    async fn realpath(
        &mut self,
        id: u32,
        path: String,
    ) -> Result<russh_sftp::protocol::Name, Self::Error> {
        let p = if path.is_empty() || path == "." {
            "/".into()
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
            handle: "root-dir".into(),
        })
    }

    async fn readdir(
        &mut self,
        id: u32,
        _handle: String,
    ) -> Result<russh_sftp::protocol::Name, Self::Error> {
        if !self.opened_dir {
            self.opened_dir = true;
            let files_lock = self.files.lock().unwrap();
            let mut list = vec![
                russh_sftp::protocol::File::dummy("."),
                russh_sftp::protocol::File::dummy(".."),
            ];
            for k in files_lock.keys() {
                list.push(russh_sftp::protocol::File::dummy(k));
            }
            Ok(russh_sftp::protocol::Name { id, files: list })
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
        _flags: russh_sftp::protocol::OpenFlags,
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
        let files = self.files.lock().unwrap();
        let content = files.get(&handle).cloned().unwrap_or_default();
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
        let mut files = self.files.lock().unwrap();
        let entry = files.entry(handle).or_default();
        let off = offset as usize;
        if entry.len() < off {
            entry.resize(off, 0);
        }
        if entry.len() == off {
            entry.extend_from_slice(&data);
        } else {
            let end = (off + data.len()).max(entry.len());
            entry.resize(end, 0);
            entry[off..off + data.len()].copy_from_slice(&data);
        }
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
        filename: String,
    ) -> Result<russh_sftp::protocol::Status, Self::Error> {
        let mut files = self.files.lock().unwrap();
        files.remove(&filename);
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

struct LiveSshServer {
    port: u16,
    host_key: PublicKey,
    authorized_keys: Arc<Mutex<Vec<PublicKey>>>,
    shutdown_tx: Option<oneshot::Sender<()>>,
}

async fn start_live_ssh_server() -> LiveSshServer {
    let host_privkey = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let host_key = host_privkey.public_key().clone();
    let config = Arc::new(server::Config {
        keys: vec![host_privkey],
        auth_rejection_time: Duration::from_millis(10),
        auth_rejection_time_initial: Some(Duration::ZERO),
        ..Default::default()
    });

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();

    let authorized_keys = Arc::new(Mutex::new(Vec::new()));
    let handler = LiveTestHandler {
        authorized_keys: authorized_keys.clone(),
        pending_channels: Arc::new(std::sync::Mutex::new(HashMap::new())),
        sftp_storage: Arc::new(std::sync::Mutex::new(HashMap::new())),
    };

    let (shutdown_tx, mut shutdown_rx) = oneshot::channel::<()>();

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = &mut shutdown_rx => {
                    break;
                }
                res = listener.accept() => {
                    let Ok((sock, _)) = res else { break; };
                    let (cfg, h) = (config.clone(), handler.clone());
                    tokio::spawn(async move {
                        if let Ok(session) = server::run_stream(cfg, sock, h).await {
                            let _ = session.await;
                        }
                    });
                }
            }
        }
    });

    LiveSshServer {
        port,
        host_key,
        authorized_keys,
        shutdown_tx: Some(shutdown_tx),
    }
}

// ---------------------------------------------------------------------------
// 2. Honeypot & Malicious Service Emulators
// ---------------------------------------------------------------------------

/// Honeypot A: Plaintext HTTP server that responds with HTTP 200 OK
async fn start_http_honeypot() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nServer: Honeypot-Web\r\nContent-Length: 13\r\n\r\nHello, world!").await;
            });
        }
    });
    port
}

/// Honeypot B: Silent Slowloris / Blackhole that accepts TCP and sends 0 bytes
async fn start_slowloris_honeypot() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((_stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(60)).await;
            });
        }
    });
    port
}

/// Honeypot C: Garbage Noise generator that immediately blasts corrupted bytes
async fn start_garbage_noise_honeypot() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let garbage = [0xDE, 0xAD, 0xBE, 0xEF, 0xFF, 0x00, 0xAA, 0x55].repeat(4096);
                let _ = stream.write_all(&garbage).await;
            });
        }
    });
    port
}

// ---------------------------------------------------------------------------
// 3. Tests Suite
// ---------------------------------------------------------------------------

#[tokio::test]
async fn test_live_ssh_end_to_end_with_keygen_and_sftp() {
    let temp = TempDir::new().unwrap();
    let ssh_dir = temp.path().join(".ssh");
    std::fs::create_dir_all(&ssh_dir).unwrap();

    // 1. Generate new Ed25519 keypair using Termaxal's key manager
    let key_result = generate_key_pair(KeyGenParams {
        algorithm: Some("ed25519".into()),
        name: Some("test_live_ed25519".into()),
        comment: Some("termaxal@live-test".into()),
        passphrase: None,
        save_to_disk: true,
        directory: Some(ssh_dir.display().to_string()),
    })
    .unwrap();

    let priv_path = PathBuf::from(&key_result.key.path);
    assert!(priv_path.exists());
    assert!(key_result.authorized_keys_line.starts_with("ssh-ed25519 "));

    // 2. Start live SSH server and authorize this generated key
    let server = start_live_ssh_server().await;
    let priv_key_content = std::fs::read_to_string(&priv_path).unwrap();
    let loaded_privkey = PrivateKey::from_openssh(&priv_key_content).unwrap();
    let client_pubkey = loaded_privkey.public_key().clone();
    server.authorized_keys.lock().await.push(client_pubkey);

    // 3. Trust server's host key
    let known_hosts_path = ssh_dir.join("known_hosts");
    russh::keys::known_hosts::learn_known_hosts_path(
        "127.0.0.1",
        server.port,
        &server.host_key,
        &known_hosts_path,
    )
    .unwrap();

    let config = EngineConfig {
        known_hosts: known_hosts_path,
        ssh_config: None,
        connect_timeout: Duration::from_secs(3),
        ..EngineConfig::default()
    };

    let engine = Engine::new(config);
    let host_spec = format!("testuser@127.0.0.1:{}", server.port);

    // 4. Connect and open real shell session with the generated key
    let open_res = engine
        .shell_open(ShellOpenParams {
            host: host_spec.clone(),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: Some("uname -a".into()),
            identity: Some(priv_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    assert_eq!(open_res.host, host_spec);
    let shell_id = open_res.shell_id;

    // Stream shell output and verify output received from server
    let shell = engine
        .get_shell(shell_id)
        .await
        .expect("shell session exists");
    tokio::time::sleep(Duration::from_millis(300)).await;
    let replay = shell.get_replay_buffer().await;
    let output_str = String::from_utf8_lossy(&replay);
    assert!(output_str.contains("executed: uname -a"));

    // 5. Test SFTP operations on the live server
    let sftp_file = "testfile.txt".to_string();
    let test_data = b"Hello from battle-proven Termaxal!".to_vec();

    // Write file
    engine
        .sftp_write(SftpWriteParams {
            host: host_spec.clone(),
            path: sftp_file.clone(),
            data_base64: Base64::encode_string(&test_data),
            offset: 0,
            truncate: true,
            identity: Some(priv_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    // Read file back and verify integrity
    let read_res = engine
        .sftp_read(SftpReadParams {
            host: host_spec.clone(),
            path: sftp_file.clone(),
            offset: 0,
            length: 1024,
            identity: Some(priv_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();
    let decoded_bytes = Base64::decode_vec(&read_res.data_base64).unwrap();
    assert_eq!(decoded_bytes, test_data);

    // List files
    let list_res = engine
        .sftp_list(SftpListParams {
            host: host_spec.clone(),
            path: "/".into(),
            identity: Some(priv_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();
    assert!(list_res.entries.iter().any(|e| e.name == sftp_file));

    // Remove file
    engine
        .sftp_remove(SftpRemoveParams {
            host: host_spec.clone(),
            path: sftp_file.clone(),
            is_dir: false,
            identity: Some(priv_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
            recursive: false,
        })
        .await
        .unwrap();

    engine.shutdown().await;
}

#[tokio::test]
async fn test_honeypots_and_error_recovery() {
    let temp = TempDir::new().unwrap();
    let known_hosts = temp.path().join("known_hosts");

    let config = EngineConfig {
        known_hosts: known_hosts.clone(),
        ssh_config: None,
        connect_timeout: Duration::from_millis(500),
        ..EngineConfig::default()
    };

    let engine = Engine::new(config);

    // --- Honeypot 1: Plaintext HTTP Web Server ---
    let http_port = start_http_honeypot().await;

    // Probe scan against HTTP honeypot
    let probe_res = run_probe_scan(ProbeScanParams {
        port: Some(http_port),
        timeout_ms: Some(300),
        custom_targets: vec!["127.0.0.1".into()],
        scan_subnet: false,
    })
    .await
    .unwrap();

    assert_eq!(probe_res.discovered_targets.len(), 1);
    let http_target = &probe_res.discovered_targets[0];
    assert!(
        !http_target.is_ssh,
        "HTTP server must NOT be classified as valid SSH"
    );
    assert!(http_target.banner.as_ref().unwrap().starts_with("HTTP"));

    // Engine connection attempt to HTTP honeypot must return error gracefully without hanging
    let http_conn = engine
        .shell_open(ShellOpenParams {
            host: format!("test@127.0.0.1:{}", http_port),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: None,
            identity: None,
            trust_host_key: None,
            key_passphrase: None,
        })
        .await;
    assert!(
        http_conn.is_err(),
        "Connecting to HTTP port must return handshake failure"
    );

    // --- Honeypot 2: Silent Slowloris / Blackhole Hang ---
    let slowloris_port = start_slowloris_honeypot().await;
    let slow_start = std::time::Instant::now();
    let slow_conn = engine
        .shell_open(ShellOpenParams {
            host: format!("test@127.0.0.1:{}", slowloris_port),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: None,
            identity: None,
            trust_host_key: None,
            key_passphrase: None,
        })
        .await;
    assert!(slow_conn.is_err());
    assert!(
        slow_start.elapsed() < Duration::from_secs(3),
        "Slowloris must be bounded by connect_timeout"
    );

    // --- Honeypot 3: Garbage / Binary Noise Blast ---
    let garbage_port = start_garbage_noise_honeypot().await;
    let garbage_conn = engine
        .shell_open(ShellOpenParams {
            host: format!("test@127.0.0.1:{}", garbage_port),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: None,
            identity: None,
            trust_host_key: None,
            key_passphrase: None,
        })
        .await;
    assert!(
        garbage_conn.is_err(),
        "Garbage stream must be cleanly rejected"
    );

    // --- Recovery Test: Engine operates normally after encountering multiple honeypots ---
    let live_server = start_live_ssh_server().await;
    let test_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    live_server
        .authorized_keys
        .lock()
        .await
        .push(test_key.public_key().clone());
    russh::keys::known_hosts::learn_known_hosts_path(
        "127.0.0.1",
        live_server.port,
        &live_server.host_key,
        &known_hosts,
    )
    .unwrap();

    let key_path = temp.path().join("id_ed25519");
    std::fs::write(&key_path, test_key.to_openssh(LineEnding::LF).unwrap()).unwrap();

    let live_conn = engine
        .shell_open(ShellOpenParams {
            host: format!("test@127.0.0.1:{}", live_server.port),
            cols: 80,
            rows: 24,
            term: "xterm".into(),
            command: Some("echo recovered".into()),
            identity: Some(key_path.display().to_string()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await;

    assert!(
        live_conn.is_ok(),
        "Engine must fully recover and connect cleanly to real server"
    );

    engine.shutdown().await;
}

#[tokio::test]
async fn test_abrupt_disconnect_and_forwarding_refusal() {
    let temp = TempDir::new().unwrap();
    let mut server = start_live_ssh_server().await;
    let test_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    server
        .authorized_keys
        .lock()
        .await
        .push(test_key.public_key().clone());

    let known_hosts = temp.path().join("known_hosts");
    russh::keys::known_hosts::learn_known_hosts_path(
        "127.0.0.1",
        server.port,
        &server.host_key,
        &known_hosts,
    )
    .unwrap();

    let key_path = temp.path().join("id_ed25519");
    std::fs::write(&key_path, test_key.to_openssh(LineEnding::LF).unwrap()).unwrap();

    let config = EngineConfig {
        known_hosts,
        ssh_config: None,
        idle_session_timeout: Duration::from_secs(5),
        ..EngineConfig::default()
    };

    let engine = Engine::new(config);
    let host_spec = format!("test@127.0.0.1:{}", server.port);

    // 1. Establish port forward to an unreachable upstream target (e.g. port 1 - closed)
    let tunnel_res = engine
        .tunnel_up(
            TunnelUpParams {
                host: host_spec.clone(),
                kind: TunnelKind::Local,
                local_port: None,
                bind: "127.0.0.1".into(),
                remote_host: "127.0.0.1".into(),
                remote_port: 1, // closed port
                identity: Some(key_path.display().to_string()),
                strict_port: false,
                persist: false,
                trust_host_key: None,
                key_passphrase: None,
            },
            None,
        )
        .await
        .unwrap();

    // Connecting to local forward should fail / be refused because target is closed
    let client_res = TcpStream::connect(("127.0.0.1", tunnel_res.tunnel.local_port)).await;
    if let Ok(mut stream) = client_res {
        let mut buf = [0u8; 16];
        let read_res = stream.read(&mut buf).await;
        assert!(
            read_res.is_err() || read_res.unwrap() == 0,
            "Unreachable forward must close stream cleanly"
        );
    }

    // 2. Abrupt server shutdown while engine session is active
    if let Some(tx) = server.shutdown_tx.take() {
        let _ = tx.send(());
    }
    tokio::time::sleep(Duration::from_millis(100)).await;

    // Query status: engine should not panic or hang
    let status = engine.status("test.sock".into()).await;
    assert!(!status.sessions.is_empty());

    engine.shutdown().await;
}
