use std::fs;
use std::time::Duration;

use termaxal_core::keymgr::{KeyInstallParams, validate_openssh_public_key};
use termaxal_core::{Engine, EngineConfig, Error};
use termaxal_testsshd as testsshd;

#[tokio::test]
async fn key_setup_tofu_password_install_and_verify() {
    let remote_root = tempfile::tempdir().unwrap();
    let local_ssh = tempfile::tempdir().unwrap();

    // Start test SSH server with NO authorized keys, only a one-time password.
    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    let server = testsshd::start(opts).await.unwrap();

    let host = format!("alice@127.0.0.1:{}", server.port());
    let known_hosts = local_ssh.path().join("known_hosts");

    let cfg = EngineConfig {
        ssh_config: None,
        known_hosts: known_hosts.clone(),
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    };
    let engine = Engine::new(cfg);

    // 1. Unknown host key must be rejected BEFORE sending password (TOFU enforced).
    let err = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: host.clone(),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect_err("expected HostKeyUnknown before password auth");
    let fp = match err {
        Error::HostKeyUnknown { fingerprint, .. } => fingerprint,
        other => panic!("expected HostKeyUnknown, got {other:?}"),
    };
    // No key should have been generated on failed TOFU.
    assert!(!local_ssh.path().join("id_ed25519").exists());

    // 2. Wrong password must fail with AuthFailed and NOT generate a key.
    let err = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: host.clone(),
                password: "wrong-password".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: Some(fp.clone()),
            },
            local_ssh.path(),
        )
        .await
        .expect_err("expected AuthFailed for wrong password");
    assert!(matches!(err, Error::AuthFailed { .. }), "got {err:?}");
    assert!(!local_ssh.path().join("id_ed25519").exists());

    // 3. Correct one-time password generates Ed25519 key, installs it, and verifies key login!
    let res = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: host.clone(),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None, // already trusted in known_hosts from step 2
            },
            local_ssh.path(),
        )
        .await
        .expect("key install should succeed");

    assert_eq!(res.user, "alice");
    assert_eq!(res.key_name, "id_ed25519");
    assert!(res.generated_new_key);
    assert!(!res.already_installed);
    assert!(
        res.verified,
        "post-install publickey login verification should succeed"
    );
    assert!(local_ssh.path().join("id_ed25519").is_file());
    assert!(local_ssh.path().join("id_ed25519.pub").is_file());

    // Verify remote authorized_keys contains the key and has proper line format.
    let ak = fs::read_to_string(remote_root.path().join(".ssh/authorized_keys")).unwrap();
    assert_eq!(ak.lines().count(), 1);
    assert!(ak.starts_with("ssh-ed25519 "));

    // 4. Running install a second time detects duplicate and does not append again.
    let res2 = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: host.clone(),
                password: "one-time-secret-42".into(),
                key_name_or_path: Some("id_ed25519".into()),
                generate_if_missing: false,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect("idempotent second install should succeed");

    assert!(!res2.generated_new_key);
    assert!(res2.already_installed);
    assert!(res2.verified);
    let ak2 = fs::read_to_string(remote_root.path().join(".ssh/authorized_keys")).unwrap();
    assert_eq!(
        ak2.lines().count(),
        1,
        "authorized_keys should not contain duplicate lines"
    );
}

#[test]
fn validate_public_key_rejects_injection_and_newlines() {
    assert!(validate_openssh_public_key("").is_err());
    assert!(validate_openssh_public_key("ssh-ed25519 AAAA\nrm -rf /").is_err());
    assert!(validate_openssh_public_key("not-a-valid-key").is_err());
}

#[cfg(unix)]
#[tokio::test]
async fn exec_surgical_install_and_readonly_precheck() {
    use std::os::unix::fs::PermissionsExt;

    let remote_root = tempfile::tempdir().unwrap();
    let local_ssh = tempfile::tempdir().unwrap();

    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    opts.allow_exec = true;
    let server = testsshd::start(opts).await.unwrap();

    let host = format!("alice@127.0.0.1:{}", server.port());
    let known_hosts = local_ssh.path().join("known_hosts");
    fs::write(&known_hosts, format!("{}\n", server.known_hosts_line())).unwrap();
    let cfg = EngineConfig {
        ssh_config: None,
        known_hosts,
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    };
    let engine = Engine::new(cfg);

    let res = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: host.clone(),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect("exec key install should succeed");

    assert!(res.verified);
    assert!(!res.already_installed);

    let ssh_dir = remote_root.path().join(".ssh");
    let ak_path = ssh_dir.join("authorized_keys");
    assert_eq!(
        fs::metadata(&ssh_dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(&ak_path).unwrap().permissions().mode() & 0o777,
        0o600
    );

    // Second run must hit read-only precheck without duplicating or touching permissions.
    let res2 = engine
        .install_key_in_dir(
            KeyInstallParams {
                host,
                password: "one-time-secret-42".into(),
                key_name_or_path: Some("id_ed25519".into()),
                generate_if_missing: false,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect("read-only precheck should succeed");
    assert!(res2.already_installed);
    assert_eq!(fs::read_to_string(&ak_path).unwrap().lines().count(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn exec_strictmodes_tightens_loose_permissions() {
    use std::os::unix::fs::PermissionsExt;

    let remote_root = tempfile::tempdir().unwrap();
    let local_ssh = tempfile::tempdir().unwrap();

    let ssh_dir = remote_root.path().join(".ssh");
    let ak_path = ssh_dir.join("authorized_keys");
    fs::create_dir_all(&ssh_dir).unwrap();
    fs::write(&ak_path, "# existing comment\n").unwrap();
    fs::set_permissions(&ssh_dir, fs::Permissions::from_mode(0o777)).unwrap();
    fs::set_permissions(&ak_path, fs::Permissions::from_mode(0o666)).unwrap();

    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    opts.allow_exec = true;
    let server = testsshd::start(opts).await.unwrap();

    let known_hosts = local_ssh.path().join("known_hosts");
    fs::write(&known_hosts, format!("{}\n", server.known_hosts_line())).unwrap();
    let engine = Engine::new(EngineConfig {
        ssh_config: None,
        known_hosts,
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    });

    let res = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: format!("alice@127.0.0.1:{}", server.port()),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect("StrictModes chmod go-w should succeed");

    assert!(res.verified);
    assert_eq!(
        fs::metadata(&ssh_dir).unwrap().permissions().mode() & 0o022,
        0
    );
    assert_eq!(
        fs::metadata(&ak_path).unwrap().permissions().mode() & 0o022,
        0
    );
}

#[cfg(unix)]
#[tokio::test]
async fn exec_unexpected_failure_rolls_back_and_reports_diagnostic() {
    use std::os::unix::fs::PermissionsExt;

    // Root ignores the read-only directory mode this test relies on, so the
    // install would legitimately succeed; only unprivileged runs can fail.
    #[cfg(target_os = "linux")]
    if std::fs::read_to_string("/proc/self/status")
        .map(|status| {
            status
                .lines()
                .any(|l| l.starts_with("Uid:") && l.split_whitespace().nth(1) == Some("0"))
        })
        .unwrap_or(false)
    {
        return;
    }

    let remote_root = tempfile::tempdir().unwrap();
    let local_ssh = tempfile::tempdir().unwrap();
    let fake_bin = tempfile::tempdir().unwrap();

    // Fake sudo that always fails (no sudo privilege) so unprivileged failure cannot escalate.
    let sudo_script = fake_bin.path().join("sudo");
    fs::write(
        &sudo_script,
        "#!/bin/sh\necho 'sudo: sorry, not allowed' >&2\nexit 1\n",
    )
    .unwrap();
    fs::set_permissions(&sudo_script, fs::Permissions::from_mode(0o755)).unwrap();

    // Make ~/.ssh read-only (0500) with no authorized_keys inside -> unexpected write blocker.
    let ssh_dir = remote_root.path().join(".ssh");
    fs::create_dir_all(&ssh_dir).unwrap();
    fs::set_permissions(&ssh_dir, fs::Permissions::from_mode(0o500)).unwrap();

    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    opts.allow_exec = true;
    opts.exec_path_prefix = Some(fake_bin.path().to_path_buf());
    let server = testsshd::start(opts).await.unwrap();

    let known_hosts = local_ssh.path().join("known_hosts");
    fs::write(&known_hosts, format!("{}\n", server.known_hosts_line())).unwrap();
    let engine = Engine::new(EngineConfig {
        ssh_config: None,
        known_hosts,
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    });

    let err = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: format!("alice@127.0.0.1:{}", server.port()),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect_err("read-only .ssh without sudo must fail with diagnostic");

    // Restore permissions before tempdir cleanup.
    let _ = fs::set_permissions(&ssh_dir, fs::Permissions::from_mode(0o700));

    let msg = err.to_string();
    assert!(
        msg.contains("Public key install aborted on"),
        "unexpected error: {msg}"
    );
    assert!(msg.contains("SSH dir:"), "missing ssh_dir diag: {msg}");
    assert!(
        !msg.contains("append-only (+a)"),
        "false +a hint on attr=n/a: {msg}"
    );
    assert!(
        !ssh_dir.join("authorized_keys").exists(),
        "authorized_keys must not be left behind"
    );
    assert!(
        !local_ssh.path().join("id_ed25519").exists(),
        "newly generated private key must be rolled back"
    );
    assert!(
        !local_ssh.path().join("id_ed25519.pub").exists(),
        "newly generated public key must be rolled back"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn exec_sudo_unlocks_immutable_and_restores_attribute() {
    use std::os::unix::fs::PermissionsExt;

    let remote_root = tempfile::tempdir().unwrap();
    let local_ssh = tempfile::tempdir().unwrap();
    let fake_bin = tempfile::tempdir().unwrap();

    let ssh_dir = remote_root.path().join(".ssh");
    let ak_path = ssh_dir.join("authorized_keys");
    fs::create_dir_all(&ssh_dir).unwrap();
    fs::write(&ak_path, "").unwrap();
    fs::set_permissions(&ssh_dir, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(&ak_path, fs::Permissions::from_mode(0o600)).unwrap();

    // Simulate +i immutable attribute via a marker file in remote_root.
    let imm_marker = remote_root.path().join(".ak_immutable");
    fs::write(&imm_marker, "1").unwrap();

    let lsattr_script = fake_bin.path().join("lsattr");
    fs::write(
        &lsattr_script,
        format!(
            "#!/bin/sh\nfor a in \"$@\"; do\n  case \"$a\" in\n    *authorized_keys)\n      if [ -f \"{}\" ]; then echo '----i---------e------- '\"$a\"; exit 0; fi\n      ;;\n  esac\ndone\necho '--------------e------- '\"$1\"\n",
            imm_marker.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&lsattr_script, fs::Permissions::from_mode(0o755)).unwrap();

    let chattr_script = fake_bin.path().join("chattr");
    fs::write(
        &chattr_script,
        format!(
            "#!/bin/sh\nif [ \"$1\" = \"-i\" ]; then rm -f \"{}\"; exit 0; fi\nif [ \"$1\" = \"+i\" ]; then touch \"{}\"; exit 0; fi\nexit 0\n",
            imm_marker.display(),
            imm_marker.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&chattr_script, fs::Permissions::from_mode(0o755)).unwrap();

    // Mock sudo supporting -n (fail to test password path) and -S -p '' sh -c <cmd>
    let sudo_script = fake_bin.path().join("sudo");
    fs::write(
        &sudo_script,
        "#!/bin/sh\nif [ \"$1\" = \"-n\" ]; then exit 1; fi\nIFS= read -r pw\n[ \"$pw\" = \"one-time-secret-42\" ] || exit 1\nwhile [ \"$#\" -gt 0 ]; do\n  case \"$1\" in\n    -S) shift;;\n    -p) shift 2;;\n    sh) shift; exec sh \"$@\";;\n    *) shift;;\n  esac\ndone\nexit 1\n",
    )
    .unwrap();
    fs::set_permissions(&sudo_script, fs::Permissions::from_mode(0o755)).unwrap();

    let mut opts = testsshd::Options::new(remote_root.path(), vec![]);
    opts.password = Some("one-time-secret-42".into());
    opts.allow_exec = true;
    opts.exec_path_prefix = Some(fake_bin.path().to_path_buf());
    let server = testsshd::start(opts).await.unwrap();

    let known_hosts = local_ssh.path().join("known_hosts");
    fs::write(&known_hosts, format!("{}\n", server.known_hosts_line())).unwrap();
    let engine = Engine::new(EngineConfig {
        ssh_config: None,
        known_hosts,
        use_agent: false,
        default_identities: false,
        connect_timeout: Duration::from_secs(10),
        keepalive_interval: Duration::from_secs(30),
        idle_session_timeout: Duration::from_secs(60),
    });

    let res = engine
        .install_key_in_dir(
            KeyInstallParams {
                host: format!("alice@127.0.0.1:{}", server.port()),
                password: "one-time-secret-42".into(),
                key_name_or_path: None,
                generate_if_missing: true,
                force_generate: false,
                key_passphrase: None,
                trust_host_key: None,
            },
            local_ssh.path(),
        )
        .await
        .expect("surgical sudo should clear +i, install key, and restore +i");

    assert!(res.verified);
    assert!(
        imm_marker.exists(),
        "+i attribute must be restored after sudo key install"
    );
    let ak_text = fs::read_to_string(&ak_path).unwrap();
    assert_eq!(ak_text.lines().count(), 1);
}
