//! Unknown SSH host keys are never trusted silently: the engine refuses with the
//! key type + fingerprint, the front-end asks the user and retries with the
//! approved fingerprint. A changed key is a hard failure that no approval overrides.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::time::Duration;

use termaxal_core::protocol::*;
use termaxal_core::{Engine, EngineConfig, Error};
use termaxal_testsshd::keys::{Algorithm, PrivateKey, ssh_key::LineEnding};
use termaxal_testsshd::{Options, TestServer};

struct Fx {
    _tmp: tempfile::TempDir,
    engine: std::sync::Arc<Engine>,
    host: String,
    identity: String,
    known_hosts: std::path::PathBuf,
    server: TestServer,
}

async fn fx(host_key: Option<PrivateKey>) -> Fx {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("root");
    std::fs::create_dir_all(&root).unwrap();
    let key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let identity = tmp.path().join("id_ed25519");
    key.write_openssh_file(&identity, LineEnding::LF).unwrap();
    std::fs::set_permissions(&identity, std::fs::Permissions::from_mode(0o600)).unwrap();
    let mut opts = Options::new(&root, vec![key.public_key().clone()]);
    opts.host_key = host_key;
    let server = termaxal_testsshd::start(opts).await.unwrap();
    let known_hosts = tmp.path().join("known_hosts");
    let config = EngineConfig {
        known_hosts: known_hosts.clone(),
        ssh_config: None,
        connect_timeout: Duration::from_secs(5),
        ..EngineConfig::default()
    };
    Fx {
        engine: Engine::with_vault(config, tmp.path().join("vault")),
        host: format!("tester@127.0.0.1:{}", server.port()),
        identity: identity.display().to_string(),
        known_hosts,
        server,
        _tmp: tmp,
    }
}

impl Fx {
    fn list(&self, trust: Option<String>) -> SftpListParams {
        SftpListParams {
            host: self.host.clone(),
            path: "/".into(),
            identity: Some(self.identity.clone()),
            trust_host_key: trust,
            key_passphrase: None,
        }
    }
    fn saved(&self) -> String {
        std::fs::read_to_string(&self.known_hosts).unwrap_or_default()
    }
}

#[tokio::test]
async fn unknown_key_is_refused_with_details_and_not_saved() {
    let f = fx(None).await;
    let err = f.engine.sftp_list(f.list(None)).await.unwrap_err();
    match err {
        Error::HostKeyUnknown {
            host,
            algorithm,
            fingerprint,
            ..
        } => {
            assert_eq!(host, "127.0.0.1");
            assert!(algorithm.contains("ed25519"), "{algorithm}");
            assert!(fingerprint.starts_with("SHA256:"));
        }
        other => panic!("expected HostKeyUnknown, got {other:?}"),
    }
    assert!(f.saved().is_empty(), "rejected key must not be saved");
    // Asking again (user rejected, nothing approved) is still refused.
    assert!(matches!(
        f.engine.sftp_list(f.list(None)).await,
        Err(Error::HostKeyUnknown { .. })
    ));
    assert!(f.saved().is_empty());
}

#[tokio::test]
async fn approved_unknown_key_is_saved_and_reused_without_approval() {
    let f = fx(None).await;
    let Err(Error::HostKeyUnknown { fingerprint, .. }) = f.engine.sftp_list(f.list(None)).await
    else {
        panic!("expected HostKeyUnknown");
    };
    f.engine
        .sftp_list(f.list(Some(fingerprint)))
        .await
        .expect("approved fingerprint connects");
    assert!(f.saved().contains("ssh-ed25519"), "{}", f.saved());
    // Later connections (other operations, reconnects) need no approval now.
    f.engine.sftp_list(f.list(None)).await.unwrap();
}

#[tokio::test]
async fn approving_a_different_fingerprint_does_not_trust_the_key() {
    let f = fx(None).await;
    let err = f
        .engine
        .sftp_list(f.list(Some("SHA256:notthekeyonthewire".into())))
        .await
        .unwrap_err();
    assert!(matches!(err, Error::HostKeyUnknown { .. }), "{err:?}");
    assert!(f.saved().is_empty());
}

#[tokio::test]
async fn changed_key_hard_fails_even_with_approval() {
    let f = fx(None).await;
    // known_hosts holds a different key for this exact host:port.
    let other = fx(None).await;
    let line = f
        .server
        .known_hosts_line()
        .split(' ')
        .next()
        .unwrap()
        .to_string();
    let other_key = other.server.known_hosts_line();
    let other_key = other_key.split_once(' ').unwrap().1;
    std::fs::write(&f.known_hosts, format!("{line} {other_key}\n")).unwrap();
    let before = f.saved();

    let Err(Error::HostKeyChanged { fingerprint, .. }) = f.engine.sftp_list(f.list(None)).await
    else {
        panic!("expected HostKeyChanged");
    };
    // Approving the new fingerprint must NOT override a changed key.
    let err = f
        .engine
        .sftp_list(f.list(Some(fingerprint)))
        .await
        .unwrap_err();
    assert!(matches!(err, Error::HostKeyChanged { .. }), "{err:?}");
    assert_eq!(f.saved(), before, "known_hosts untouched");
}

#[tokio::test]
async fn tunnels_use_the_same_check() {
    let f = fx(None).await;
    let p = TunnelUpParams {
        kind: TunnelKind::Local,
        host: f.host.clone(),
        remote_host: "127.0.0.1".into(),
        remote_port: 9,
        local_port: None,
        bind: "127.0.0.1".into(),
        strict_port: false,
        persist: false,
        identity: Some(f.identity.clone()),
        trust_host_key: None,
        key_passphrase: None,
    };
    let err = f.engine.tunnel_up(p, None).await.unwrap_err();
    assert!(matches!(err, Error::HostKeyUnknown { .. }), "{err:?}");
    assert!(f.saved().is_empty());
}
