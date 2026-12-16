//! The emulator integration flow at engine level: a password-only
//! termaxal-testsshd with the interactive shell enabled, one-time-password
//! key install, then a shell channel that runs a typed command and returns
//! its output. This is the same sequence the Android integration test drives
//! through the UI against the server on the CI runner host.

use std::sync::Arc;
use std::time::Duration;

use termaxal_core::ipc::{Client, Dispatcher};
use termaxal_core::keymgr::KeyInstallParams;
use termaxal_core::protocol::{ShellOpenParams, ShellStreamParams, ShellStreamResult, method};
use termaxal_core::{Engine, EngineConfig};
use termaxal_testsshd as testsshd;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Reads from the shell stream until `needle` appears (or the timeout hits).
async fn read_until(reader: &mut (impl AsyncReadExt + Unpin), needle: &str, seen: &mut String) {
    let mut buf = [0u8; 1024];
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while !seen.contains(needle) {
        let n = tokio::time::timeout_at(deadline, reader.read(&mut buf))
            .await
            .unwrap_or_else(|_| panic!("timed out waiting for {needle:?}; saw {seen:?}"))
            .expect("shell stream read");
        assert!(
            n > 0,
            "shell stream closed waiting for {needle:?}; saw {seen:?}"
        );
        seen.push_str(&String::from_utf8_lossy(&buf[..n]));
    }
}

#[tokio::test]
async fn password_install_then_interactive_shell_runs_command() {
    let remote_root = tempfile::tempdir().unwrap();
    let local = tempfile::tempdir().unwrap();
    let local_ssh = local.path().join(".ssh");
    std::fs::create_dir_all(&local_ssh).unwrap();

    // No authorized keys up front: password auth + key install, like a
    // first connection from the app. Shell on, exec off (install falls
    // back to SFTP, as in the emulator job).
    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    opts.allow_shell = true;
    let server = testsshd::start(opts).await.unwrap();
    let host = format!("tester@127.0.0.1:{}", server.port());

    let cfg = EngineConfig {
        ssh_config: None,
        known_hosts: local_ssh.join("known_hosts"),
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    };
    let engine = Engine::with_vault(cfg, local.path().join("vault.json"));

    // Trust the host key the way the TOFU prompt does: the first attempt
    // reports the fingerprint, the retry approves it.
    let install = |trust: Option<String>| KeyInstallParams {
        host: host.clone(),
        password: "one-time-secret-42".into(),
        key_name_or_path: None,
        generate_if_missing: true,
        force_generate: false,
        key_passphrase: None,
        trust_host_key: trust,
    };
    let err = engine
        .install_key_in_dir(install(None), &local_ssh)
        .await
        .expect_err("unknown host key must be reported first");
    let fingerprint = match err {
        termaxal_core::Error::HostKeyUnknown { fingerprint, .. } => fingerprint,
        other => panic!("expected HostKeyUnknown, got {other:?}"),
    };
    let installed = engine
        .install_key_in_dir(install(Some(fingerprint)), &local_ssh)
        .await
        .expect("key install with one-time password");
    assert!(installed.verified, "installed key should log in");

    // Open the interactive shell with the installed key.
    let opened = engine
        .shell_open(ShellOpenParams {
            host: host.clone(),
            term: "xterm-256color".into(),
            cols: 80,
            rows: 24,
            command: None,
            identity: Some(installed.key_path.clone()),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .expect("shell.open against testsshd");
    let shells = engine.shell_list().await;
    assert_eq!(shells.len(), 1);
    assert!(shells[0].alive);

    // Attach through the IPC dispatcher, as the GUI terminal does.
    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: "test.sock".into(),
        shutdown: Arc::new(tokio::sync::Notify::new()),
    });
    tokio::spawn(dispatcher.serve_connection(server_io));
    let mut client = Client::new(client_io);
    let stream: ShellStreamResult = client
        .call(
            method::SHELL_STREAM,
            ShellStreamParams {
                shell_id: opened.shell_id,
                replay: true,
                size_events: false,
            },
        )
        .await
        .unwrap();
    assert!(stream.connected);
    let (mut reader, mut writer) = client.into_parts();

    let mut seen = String::new();
    read_until(&mut reader, "termaxal-testsshd ready", &mut seen).await;

    // Arithmetic makes the output distinct from the echoed input line.
    writer
        .write_all(b"echo termaxal-e2e-ok-$((40+2))\r")
        .await
        .unwrap();
    writer.flush().await.unwrap();
    read_until(&mut reader, "termaxal-e2e-ok-42", &mut seen).await;

    writer.write_all(b"exit\r").await.unwrap();
    writer.flush().await.unwrap();
    read_until(&mut reader, "logout", &mut seen).await;

    engine.shutdown().await;
}
