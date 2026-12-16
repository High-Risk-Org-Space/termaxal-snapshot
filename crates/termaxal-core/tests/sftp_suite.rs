//! The `sftp.*` engine operations against a real SSH/SFTP server
//! (termaxal-testsshd, serving a temp folder), checked against the files on disk.
//! Unix only: it checks permission bits and symlinks.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use base64ct::{Base64, Encoding};
use termaxal_core::protocol::*;
use termaxal_core::{Engine, EngineConfig};
use termaxal_testsshd::keys::{Algorithm, PrivateKey, ssh_key::LineEnding};
use termaxal_testsshd::{Options, TestServer};

struct Fixture {
    _tmp: tempfile::TempDir,
    root: std::path::PathBuf,
    outside: std::path::PathBuf,
    engine: Arc<Engine>,
    host: String,
    identity: String,
    _server: TestServer,
}

impl Fixture {
    fn target(&self) -> SftpTarget {
        SftpTarget {
            host: self.host.clone(),
            identity: Some(self.identity.clone()),
            trust_host_key: None,
            key_passphrase: None,
        }
    }
    fn disk(&self, rel: &str) -> std::path::PathBuf {
        self.root.join(rel)
    }
    async fn read_all(&self, path: &str, chunk: u32) -> (Vec<u8>, usize) {
        let mut out = vec![];
        let mut calls = 0;
        loop {
            calls += 1;
            let r = self
                .engine
                .sftp_read(SftpReadParams {
                    host: self.host.clone(),
                    path: path.into(),
                    offset: out.len() as u64,
                    length: chunk,
                    identity: Some(self.identity.clone()),
                    trust_host_key: None,
                    key_passphrase: None,
                })
                .await
                .unwrap();
            let data = Base64::decode_vec(&r.data_base64).unwrap();
            assert_eq!(data.len(), r.bytes_read);
            if !r.eof {
                assert_eq!(
                    data.len(),
                    chunk as usize,
                    "a read that isn't at the end must be full"
                );
            }
            out.extend(data);
            if r.eof {
                return (out, calls);
            }
        }
    }
}

async fn fixture() -> Fixture {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("root");
    let outside = tmp.path().join("outside");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::create_dir_all(&outside).unwrap();

    let key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
    let identity = tmp.path().join("id_ed25519");
    key.write_openssh_file(&identity, LineEnding::LF).unwrap();
    std::fs::set_permissions(&identity, std::fs::Permissions::from_mode(0o600)).unwrap();

    let mut opts = Options::new(&root, vec![key.public_key().clone()]);
    opts.max_read = Some(32 * 1024); // like a real server, fewer bytes than asked
    let server = termaxal_testsshd::start(opts).await.unwrap();
    let known_hosts = tmp.path().join("known_hosts");
    std::fs::write(&known_hosts, format!("{}\n", server.known_hosts_line())).unwrap();

    let config = EngineConfig {
        known_hosts,
        ssh_config: None,
        connect_timeout: Duration::from_secs(5),
        ..EngineConfig::default()
    };
    let vault = tmp.path().join("vault");
    Fixture {
        engine: Engine::with_vault(config, vault),
        host: format!("tester@127.0.0.1:{}", server.port()),
        identity: identity.display().to_string(),
        root,
        outside,
        _server: server,
        _tmp: tmp,
    }
}

fn mtime(p: &Path) -> u64 {
    std::fs::symlink_metadata(p)
        .unwrap()
        .modified()
        .unwrap()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).unwrap().permissions().mode() & 0o7777
}

#[tokio::test]
async fn reads_fill_the_buffer_despite_short_server_reads() {
    let f = fixture().await;
    let data: Vec<u8> = (0..2_000_000u32).map(|i| (i * 7 + i / 255) as u8).collect();
    std::fs::write(f.disk("big.bin"), &data).unwrap();

    let (got, calls) = f.read_all("/big.bin", 512 * 1024).await;
    assert_eq!(got.len(), data.len());
    assert!(got == data, "content differs");
    assert_eq!(calls, 4, "2,000,000 bytes in 512 KiB requests");

    // Exactly a multiple of the chunk: the last full read is not eof, the next is empty.
    std::fs::write(f.disk("exact.bin"), vec![1u8; 64 * 1024]).unwrap();
    let (got, calls) = f.read_all("exact.bin", 32 * 1024).await;
    assert_eq!((got.len(), calls), (64 * 1024, 3));
}

#[tokio::test]
async fn stat_walk_mkdir_and_recursive_remove() {
    let f = fixture().await;
    let t = f.target();
    std::fs::create_dir_all(f.disk("d/sub/deeper")).unwrap();
    std::fs::write(f.disk("d/a.txt"), "a").unwrap();
    std::fs::write(f.disk("d/sub/b.txt"), "bb").unwrap();
    std::fs::write(f.outside.join("precious"), "keep").unwrap();
    std::os::unix::fs::symlink(&f.outside, f.disk("d/sub/link-out")).unwrap();

    let st = f
        .engine
        .sftp_stat(SftpStatParams {
            target: t.clone(),
            path: "/d/a.txt".into(),
            follow: false,
        })
        .await
        .unwrap();
    assert!(st.exists);
    assert_eq!(st.entry.as_ref().unwrap().size, 1);
    let missing = f
        .engine
        .sftp_stat(SftpStatParams {
            target: t.clone(),
            path: "/nope".into(),
            follow: false,
        })
        .await
        .unwrap();
    assert!(!missing.exists);
    let link = f
        .engine
        .sftp_stat(SftpStatParams {
            target: t.clone(),
            path: "/d/sub/link-out".into(),
            follow: false,
        })
        .await
        .unwrap();
    assert!(link.entry.unwrap().is_symlink);
    assert_eq!(
        link.link_target.as_deref(),
        Some(f.outside.to_str().unwrap())
    );

    let w = f
        .engine
        .sftp_walk(SftpWalkParams {
            target: t.clone(),
            path: "/d".into(),
            max_entries: 1000,
        })
        .await
        .unwrap();
    let mut paths: Vec<_> = w.entries.iter().map(|e| e.path.as_str()).collect();
    paths.sort();
    assert_eq!(
        paths,
        ["a.txt", "sub", "sub/b.txt", "sub/deeper", "sub/link-out"]
    );
    assert!(!w.truncated);
    let w = f
        .engine
        .sftp_walk(SftpWalkParams {
            target: t.clone(),
            path: "/d".into(),
            max_entries: 2,
        })
        .await
        .unwrap();
    assert!(w.truncated && w.entries.len() == 2);

    f.engine
        .sftp_mkdir(SftpMkdirParams {
            host: f.host.clone(),
            path: "/x/y/z".into(),
            parents: true,
            identity: t.identity.clone(),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();
    assert!(f.disk("x/y/z").is_dir());
    // Again: already there is fine with parents.
    f.engine
        .sftp_mkdir(SftpMkdirParams {
            host: f.host.clone(),
            path: "/x/y/z".into(),
            parents: true,
            identity: t.identity.clone(),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();

    // A link to a folder, removed "recursively" as if it were a folder: only the
    // link goes, the folder it points to keeps its files.
    std::os::unix::fs::symlink(&f.outside, f.disk("link-to-outside")).unwrap();
    f.engine
        .sftp_remove(SftpRemoveParams {
            host: f.host.clone(),
            path: "/link-to-outside".into(),
            is_dir: true,
            recursive: true,
            identity: t.identity.clone(),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();
    assert!(std::fs::symlink_metadata(f.disk("link-to-outside")).is_err());
    assert_eq!(
        std::fs::read_to_string(f.outside.join("precious")).unwrap(),
        "keep"
    );

    // A socket is neither a folder nor a link (its type bits contain the folder bit).
    let _sock = std::os::unix::net::UnixListener::bind(f.disk("d/sock")).unwrap();
    let w = f
        .engine
        .sftp_walk(SftpWalkParams {
            target: t.clone(),
            path: "/d".into(),
            max_entries: 1000,
        })
        .await
        .unwrap();
    let sock = w.entries.iter().find(|e| e.path == "sock").unwrap();
    assert!(!sock.is_dir && !sock.is_symlink);

    f.engine
        .sftp_remove(SftpRemoveParams {
            host: f.host.clone(),
            path: "/d".into(),
            is_dir: true,
            recursive: true,
            identity: t.identity.clone(),
            trust_host_key: None,
            key_passphrase: None,
        })
        .await
        .unwrap();
    assert!(!f.disk("d").exists());
    assert_eq!(
        std::fs::read_to_string(f.outside.join("precious")).unwrap(),
        "keep",
        "links are not followed"
    );
}

#[tokio::test]
async fn rename_overwrite_and_setstat() {
    let f = fixture().await;
    let t = f.target();
    std::fs::write(f.disk("new"), "new").unwrap();
    std::fs::write(f.disk("old"), "old").unwrap();
    std::fs::create_dir(f.disk("dir")).unwrap();

    let refused = f
        .engine
        .sftp_rename(SftpRenameParams {
            target: t.clone(),
            from: "/new".into(),
            to: "/old".into(),
            overwrite: false,
        })
        .await;
    assert!(refused.is_err());
    assert_eq!(std::fs::read_to_string(f.disk("old")).unwrap(), "old");

    f.engine
        .sftp_rename(SftpRenameParams {
            target: t.clone(),
            from: "/new".into(),
            to: "/old".into(),
            overwrite: true,
        })
        .await
        .unwrap();
    assert_eq!(std::fs::read_to_string(f.disk("old")).unwrap(), "new");
    assert!(!f.disk("new").exists());
    let names: Vec<_> = std::fs::read_dir(&f.root)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(names.len(), 2, "no leftover moved-aside file: {names:?}");

    let into_dir = f
        .engine
        .sftp_rename(SftpRenameParams {
            target: t.clone(),
            from: "/old".into(),
            to: "/dir".into(),
            overwrite: true,
        })
        .await;
    assert!(into_dir.is_err(), "a folder is never replaced");
    f.engine
        .sftp_rename(SftpRenameParams {
            target: t.clone(),
            from: "/old".into(),
            to: "/dir/moved".into(),
            overwrite: false,
        })
        .await
        .unwrap();
    assert!(f.disk("dir/moved").is_file());

    f.engine
        .sftp_setstat(SftpSetstatParams {
            target: t.clone(),
            path: "/dir/moved".into(),
            permissions: Some(0o100640),
            mtime: Some(1_600_000_000),
        })
        .await
        .unwrap();
    assert_eq!(mode(&f.disk("dir/moved")), 0o640);
    assert_eq!(mtime(&f.disk("dir/moved")), 1_600_000_000);
}

#[tokio::test]
async fn copy_files_and_trees() {
    let f = fixture().await;
    let t = f.target();
    std::fs::create_dir_all(f.disk("src/sub")).unwrap();
    let big: Vec<u8> = (0..700_000u32).map(|i| i as u8).collect();
    std::fs::write(f.disk("src/big"), &big).unwrap();
    std::fs::write(f.disk("src/sub/s.sh"), "#!/bin/sh").unwrap();
    std::fs::set_permissions(
        f.disk("src/sub/s.sh"),
        std::fs::Permissions::from_mode(0o751),
    )
    .unwrap();
    std::os::unix::fs::symlink("sub/s.sh", f.disk("src/ln")).unwrap();
    let when =
        std::fs::FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(1_500_000_000));
    std::fs::File::options()
        .write(true)
        .open(f.disk("src/big"))
        .unwrap()
        .set_times(when)
        .unwrap();

    let r = f
        .engine
        .sftp_copy(SftpCopyParams {
            target: t.clone(),
            from: "/src/big".into(),
            to: "/big-copy".into(),
            overwrite: false,
        })
        .await
        .unwrap();
    assert_eq!((r.files, r.bytes), (1, 700_000));
    assert!(std::fs::read(f.disk("big-copy")).unwrap() == big);
    assert_eq!(mtime(&f.disk("big-copy")), 1_500_000_000);
    let again = f
        .engine
        .sftp_copy(SftpCopyParams {
            target: t.clone(),
            from: "/src/big".into(),
            to: "/big-copy".into(),
            overwrite: false,
        })
        .await;
    assert!(again.is_err(), "no silent overwrite");

    let r = f
        .engine
        .sftp_copy(SftpCopyParams {
            target: t.clone(),
            from: "/src".into(),
            to: "/dst".into(),
            overwrite: false,
        })
        .await
        .unwrap();
    assert_eq!((r.files, r.links_skipped), (2, 1));
    assert_eq!(
        std::fs::read_to_string(f.disk("dst/sub/s.sh")).unwrap(),
        "#!/bin/sh"
    );
    assert_eq!(mode(&f.disk("dst/sub/s.sh")), 0o751);
    assert!(
        !f.disk("dst/ln").exists(),
        "links are not recreated (servers disagree on SYMLINK's argument order)"
    );

    let into_self = f
        .engine
        .sftp_copy(SftpCopyParams {
            target: t.clone(),
            from: "/src".into(),
            to: "/src/inner".into(),
            overwrite: false,
        })
        .await;
    assert!(into_self.is_err());
}
