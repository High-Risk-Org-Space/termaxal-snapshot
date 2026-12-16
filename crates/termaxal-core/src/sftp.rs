//! SFTP file operations behind the `sftp.*` IPC methods: what a file browser
//! needs (list, stat, walk, read/write in chunks, rename/move, copy, chmod and
//! times, recursive mkdir/remove). Recursive work happens here, next to the SSH
//! connection, instead of one IPC round trip per entry.

use std::sync::Arc;

use base64ct::{Base64, Encoding};
use russh_sftp::client::SftpSession;
use russh_sftp::client::error::Error as SftpError;
use russh_sftp::protocol::{FileAttributes, OpenFlags, StatusCode};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::protocol::{
    SftpCopyParams, SftpCopyResult, SftpEntry, SftpListParams, SftpListResult, SftpMkdirParams,
    SftpReadParams, SftpReadResult, SftpRemoveParams, SftpRenameParams, SftpSetstatParams,
    SftpStatParams, SftpStatResult, SftpTarget, SftpWalkParams, SftpWalkResult, SftpWriteParams,
    SftpWriteResult,
};
use crate::ssh::{ConnectOptions, SecretString};
use crate::tunnel::Engine;
use crate::{Error, Result};

/// Bytes moved per request when the daemon copies a file itself.
const COPY_CHUNK: usize = 256 * 1024;

fn fail(what: &str, e: impl std::fmt::Display) -> Error {
    Error::Other(format!("sftp {what} failed: {e}"))
}

fn not_found(e: &SftpError) -> bool {
    matches!(e, SftpError::Status(s) if s.status_code == StatusCode::NoSuchFile)
}

/// "dir" + "name" with exactly one slash between.
pub fn join(dir: &str, name: &str) -> String {
    if dir.is_empty() || dir == "." {
        name.to_string()
    } else if dir.ends_with('/') {
        format!("{dir}{name}")
    } else {
        format!("{dir}/{name}")
    }
}

const S_IFMT: u32 = 0o170000;

/// File type from the mode bits. (`FileAttributes::is_dir` tests single bits, so
/// sockets and block devices, whose type codes contain the directory bit, would
/// count as folders and be walked into.)
fn is_dir(meta: &FileAttributes) -> bool {
    meta.permissions.is_some_and(|m| m & S_IFMT == 0o040000)
}

fn is_link(meta: &FileAttributes) -> bool {
    meta.permissions.is_some_and(|m| m & S_IFMT == 0o120000)
}

fn entry(name: String, path: String, meta: &FileAttributes) -> SftpEntry {
    SftpEntry {
        name,
        path,
        is_dir: is_dir(meta),
        is_symlink: is_link(meta),
        size: meta.size.unwrap_or(0),
        modified: meta.mtime.map(|m| m as u64).unwrap_or(0),
        permissions: meta.permissions,
    }
}

fn basename(path: &str) -> String {
    path.trim_end_matches('/')
        .rsplit('/')
        .next()
        .unwrap_or(path)
        .to_string()
}

impl Engine {
    async fn sftp_session(
        &self,
        host: &str,
        identity: &Option<String>,
        trust_host_key: &Option<String>,
        key_passphrase: &Option<String>,
    ) -> Result<Arc<SftpSession>> {
        let target = self.resolve_target(host).await?;
        let opts = ConnectOptions {
            identity: identity.as_ref().map(Into::into),
            trust_host_key: trust_host_key.clone(),
            key_passphrase: key_passphrase.as_deref().map(SecretString::new),
        };
        self.pool.sftp(&target, &opts).await
    }

    async fn sftp_for(&self, t: &SftpTarget) -> Result<Arc<SftpSession>> {
        self.sftp_session(&t.host, &t.identity, &t.trust_host_key, &t.key_passphrase)
            .await
    }

    pub async fn sftp_list(&self, p: SftpListParams) -> Result<SftpListResult> {
        let target = self.resolve_target(&p.host).await?;
        let sftp = self
            .sftp_session(&p.host, &p.identity, &p.trust_host_key, &p.key_passphrase)
            .await?;
        let canonical_path = sftp
            .canonicalize(&p.path)
            .await
            .map_err(|e| fail("canonicalize", e))?;
        let read_dir = sftp
            .read_dir(&canonical_path)
            .await
            .map_err(|e| fail("read_dir", e))?;

        let mut entries = Vec::new();
        for e in read_dir {
            entries.push(entry(e.file_name(), e.path(), &e.metadata()));
        }
        entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then_with(|| a.name.cmp(&b.name)));
        Ok(SftpListResult {
            host: target.display(),
            path: p.path,
            canonical_path,
            entries,
        })
    }

    /// Reads up to `length` bytes. Servers cap the bytes per SFTP read (OpenSSH:
    /// 255 KiB), so this keeps reading until the buffer is full or the file ends;
    /// `eof` is only set when the end was actually reached.
    pub async fn sftp_read(&self, p: SftpReadParams) -> Result<SftpReadResult> {
        let sftp = self
            .sftp_session(&p.host, &p.identity, &p.trust_host_key, &p.key_passphrase)
            .await?;
        let mut file = sftp
            .open_with_flags(&p.path, OpenFlags::READ)
            .await
            .map_err(|e| fail("open", e))?;

        use tokio::io::AsyncSeekExt;
        if p.offset > 0 {
            file.seek(std::io::SeekFrom::Start(p.offset))
                .await
                .map_err(Error::Io)?;
        }
        let mut buf = vec![0u8; p.length as usize];
        let mut filled = 0;
        let mut eof = false;
        while filled < buf.len() {
            let n = file.read(&mut buf[filled..]).await.map_err(Error::Io)?;
            if n == 0 {
                eof = true;
                break;
            }
            filled += n;
        }
        buf.truncate(filled);
        Ok(SftpReadResult {
            path: p.path,
            data_base64: Base64::encode_string(&buf),
            bytes_read: filled,
            eof,
        })
    }

    pub async fn sftp_write(&self, p: SftpWriteParams) -> Result<SftpWriteResult> {
        let sftp = self
            .sftp_session(&p.host, &p.identity, &p.trust_host_key, &p.key_passphrase)
            .await?;
        let bytes = Base64::decode_vec(&p.data_base64)
            .map_err(|e| Error::InvalidParams(format!("invalid base64: {e}")))?;

        let mut flags = OpenFlags::WRITE | OpenFlags::CREATE;
        if p.truncate {
            flags |= OpenFlags::TRUNCATE;
        }
        let mut file = sftp
            .open_with_flags(&p.path, flags)
            .await
            .map_err(|e| fail("open", e))?;

        use tokio::io::AsyncSeekExt;
        if p.offset > 0 {
            file.seek(std::io::SeekFrom::Start(p.offset))
                .await
                .map_err(Error::Io)?;
        }
        file.write_all(&bytes).await.map_err(Error::Io)?;
        file.flush().await.map_err(Error::Io)?;
        Ok(SftpWriteResult {
            path: p.path,
            bytes_written: bytes.len(),
        })
    }

    pub async fn sftp_remove(&self, p: SftpRemoveParams) -> Result<()> {
        let sftp = self
            .sftp_session(&p.host, &p.identity, &p.trust_host_key, &p.key_passphrase)
            .await?;
        // What is actually there decides, not the caller's is_dir: a link to a
        // folder is removed as a link, never emptied.
        let folder = match sftp.symlink_metadata(&p.path).await {
            Ok(meta) => is_dir(&meta),
            // Minimal servers without LSTAT: trust the caller, but never recurse.
            Err(SftpError::Status(st)) if st.status_code == StatusCode::OpUnsupported => {
                p.is_dir && !p.recursive
            }
            Err(e) => return Err(fail("stat", e)),
        };
        if folder && p.recursive {
            let walk = walk(&sftp, &p.path, usize::MAX).await?;
            // Deepest first, so every directory is empty when its turn comes.
            let mut items = walk.entries;
            items.sort_by_key(|e| std::cmp::Reverse(e.path.matches('/').count()));
            for e in items {
                let full = join(&p.path, &e.path);
                if e.is_dir && !e.is_symlink {
                    sftp.remove_dir(&full)
                        .await
                        .map_err(|err| fail(&format!("remove_dir {full}"), err))?;
                } else {
                    sftp.remove_file(&full)
                        .await
                        .map_err(|err| fail(&format!("remove_file {full}"), err))?;
                }
            }
        }
        if folder {
            sftp.remove_dir(&p.path)
                .await
                .map_err(|e| fail("remove_dir", e))?;
        } else {
            sftp.remove_file(&p.path)
                .await
                .map_err(|e| fail("remove_file", e))?;
        }
        Ok(())
    }

    pub async fn sftp_mkdir(&self, p: SftpMkdirParams) -> Result<()> {
        let sftp = self
            .sftp_session(&p.host, &p.identity, &p.trust_host_key, &p.key_passphrase)
            .await?;
        if p.parents {
            mkdir_p(&sftp, &p.path).await
        } else {
            sftp.create_dir(&p.path)
                .await
                .map_err(|e| fail("create_dir", e))
        }
    }

    pub async fn sftp_stat(&self, p: SftpStatParams) -> Result<SftpStatResult> {
        let sftp = self.sftp_for(&p.target).await?;
        let meta = if p.follow {
            sftp.metadata(&p.path).await
        } else {
            sftp.symlink_metadata(&p.path).await
        };
        match meta {
            Ok(meta) => {
                let link_target = if is_link(&meta) {
                    sftp.read_link(&p.path).await.ok()
                } else {
                    None
                };
                Ok(SftpStatResult {
                    entry: Some(entry(basename(&p.path), p.path.clone(), &meta)),
                    path: p.path,
                    exists: true,
                    link_target,
                })
            }
            Err(e) if not_found(&e) => Ok(SftpStatResult {
                path: p.path,
                exists: false,
                entry: None,
                link_target: None,
            }),
            Err(e) => Err(fail("stat", e)),
        }
    }

    pub async fn sftp_walk(&self, p: SftpWalkParams) -> Result<SftpWalkResult> {
        let sftp = self.sftp_for(&p.target).await?;
        walk(&sftp, &p.path, p.max_entries).await
    }

    pub async fn sftp_rename(&self, p: SftpRenameParams) -> Result<()> {
        let sftp = self.sftp_for(&p.target).await?;
        rename(&sftp, &p.from, &p.to, p.overwrite).await
    }

    pub async fn sftp_setstat(&self, p: SftpSetstatParams) -> Result<()> {
        let sftp = self.sftp_for(&p.target).await?;
        let attrs = FileAttributes {
            permissions: p.permissions.map(|m| m & 0o7777),
            mtime: p.mtime.map(|t| t as u32),
            atime: p.mtime.map(|t| t as u32),
            ..Default::default()
        };
        sftp.set_metadata(&p.path, attrs)
            .await
            .map_err(|e| fail("setstat", e))
    }

    /// Copies a file or a directory tree on the server (through this daemon;
    /// SFTP v3 has no server-side copy). Keeps permissions and modification times;
    /// symlinks are skipped (counted in `links_skipped`).
    pub async fn sftp_copy(&self, p: SftpCopyParams) -> Result<SftpCopyResult> {
        let sftp = self.sftp_for(&p.target).await?;
        let from = p.from.trim_end_matches('/');
        let to = p.to.trim_end_matches('/');
        if to == from || to.starts_with(&format!("{from}/")) {
            return Err(Error::InvalidParams(
                "cannot copy a folder into itself".into(),
            ));
        }
        let meta = sftp
            .symlink_metadata(from)
            .await
            .map_err(|e| fail("stat", e))?;
        let mut out = SftpCopyResult {
            files: 0,
            bytes: 0,
            links_skipped: 0,
        };
        if !is_dir(&meta) {
            copy_one(&sftp, from, to, &meta, p.overwrite, &mut out).await?;
            return Ok(out);
        }
        mkdir_p(&sftp, to).await?;
        let tree = walk(&sftp, from, usize::MAX).await?;
        for e in &tree.entries {
            let (src, dst) = (join(from, &e.path), join(to, &e.path));
            if e.is_dir && !e.is_symlink {
                mkdir_p(&sftp, &dst).await?;
            } else {
                let meta = sftp
                    .symlink_metadata(&src)
                    .await
                    .map_err(|err| fail("stat", err))?;
                copy_one(&sftp, &src, &dst, &meta, p.overwrite, &mut out).await?;
            }
        }
        if let Some(perm) = meta.permissions {
            let _ = sftp
                .set_metadata(
                    to,
                    FileAttributes {
                        permissions: Some(perm & 0o7777),
                        ..Default::default()
                    },
                )
                .await;
        }
        Ok(out)
    }
}

/// Everything below `root`, breadth first; symlinked directories aren't entered.
async fn walk(sftp: &SftpSession, root: &str, max: usize) -> Result<SftpWalkResult> {
    let root = sftp
        .canonicalize(root)
        .await
        .map_err(|e| fail("canonicalize", e))?;
    let mut entries = vec![];
    let mut dirs = vec![String::new()];
    let mut truncated = false;
    'outer: while let Some(rel) = dirs.pop() {
        let dir = if rel.is_empty() {
            root.clone()
        } else {
            join(&root, &rel)
        };
        let list = sftp
            .read_dir(&dir)
            .await
            .map_err(|e| fail(&format!("read_dir {dir}"), e))?;
        for e in list {
            let name = e.file_name();
            if name == "." || name == ".." {
                continue;
            }
            if entries.len() >= max {
                truncated = true;
                break 'outer;
            }
            let rel_path = if rel.is_empty() {
                name.clone()
            } else {
                format!("{rel}/{name}")
            };
            let meta = e.metadata();
            if is_dir(&meta) {
                dirs.push(rel_path.clone());
            }
            entries.push(entry(name, rel_path, &meta));
        }
    }
    Ok(SftpWalkResult {
        root,
        entries,
        truncated,
    })
}

async fn mkdir_p(sftp: &SftpSession, path: &str) -> Result<()> {
    let mut cur = if path.starts_with('/') {
        "/".to_string()
    } else {
        String::new()
    };
    for part in path.split('/').filter(|p| !p.is_empty() && *p != ".") {
        cur = if cur.is_empty() {
            part.to_string()
        } else {
            join(&cur, part)
        };
        match sftp.metadata(&cur).await {
            Ok(m) if is_dir(&m) => continue,
            Ok(_) => return Err(Error::Other(format!("{cur} exists and is not a folder"))),
            Err(e) if not_found(&e) => sftp
                .create_dir(&cur)
                .await
                .map_err(|e| fail(&format!("create_dir {cur}"), e))?,
            Err(e) => return Err(fail(&format!("stat {cur}"), e)),
        }
    }
    Ok(())
}

async fn rename(sftp: &SftpSession, from: &str, to: &str, overwrite: bool) -> Result<()> {
    let existing = match sftp.symlink_metadata(to).await {
        Ok(m) => Some(m),
        Err(e) if not_found(&e) => None,
        Err(e) => return Err(fail("stat", e)),
    };
    let Some(existing) = existing else {
        return sftp.rename(from, to).await.map_err(|e| fail("rename", e));
    };
    if !overwrite {
        return Err(Error::Other(format!("{to} already exists")));
    }
    if is_dir(&existing) {
        return Err(Error::Other(format!(
            "{to} is a folder; it is not replaced"
        )));
    }
    // Move the old file aside, rename, then delete it; put it back on failure.
    let aside = format!("{to}.termaxal-replaced-{:08x}", rand::random::<u32>());
    sftp.rename(to, &aside)
        .await
        .map_err(|e| fail("rename (move aside)", e))?;
    match sftp.rename(from, to).await {
        Ok(()) => {
            let _ = sftp.remove_file(&aside).await;
            Ok(())
        }
        Err(e) => {
            let _ = sftp.rename(&aside, to).await;
            Err(fail("rename", e))
        }
    }
}

async fn copy_one(
    sftp: &SftpSession,
    src: &str,
    dst: &str,
    meta: &FileAttributes,
    overwrite: bool,
    out: &mut SftpCopyResult,
) -> Result<()> {
    match sftp.symlink_metadata(dst).await {
        Ok(_) if !overwrite => return Err(Error::Other(format!("{dst} already exists"))),
        Ok(m) if is_dir(&m) => return Err(Error::Other(format!("{dst} is a folder"))),
        Ok(_) => sftp
            .remove_file(dst)
            .await
            .map_err(|e| fail("remove_file", e))?,
        Err(e) if not_found(&e) => {}
        Err(e) => return Err(fail("stat", e)),
    }
    if is_link(meta) {
        // Not recreated: servers disagree on the order of SSH_FXP_SYMLINK's two
        // paths (OpenSSH swaps them), so a copied link could point the wrong way.
        out.links_skipped += 1;
        return Ok(());
    }
    let mut r = sftp
        .open_with_flags(src, OpenFlags::READ)
        .await
        .map_err(|e| fail("open", e))?;
    let mut w = sftp
        .open_with_flags(
            dst,
            OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE,
        )
        .await
        .map_err(|e| fail("open", e))?;
    let mut buf = vec![0u8; COPY_CHUNK];
    loop {
        let n = r.read(&mut buf).await.map_err(Error::Io)?;
        if n == 0 {
            break;
        }
        w.write_all(&buf[..n]).await.map_err(Error::Io)?;
        out.bytes += n as u64;
    }
    w.flush().await.map_err(Error::Io)?;
    w.shutdown().await.map_err(Error::Io)?;
    out.files += 1;
    let attrs = FileAttributes {
        permissions: meta.permissions.map(|p| p & 0o7777),
        mtime: meta.mtime,
        atime: meta.mtime,
        ..Default::default()
    };
    sftp.set_metadata(dst, attrs)
        .await
        .map_err(|e| fail("setstat", e))
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh_sftp::protocol::Status;

    fn attrs(mode: Option<u32>) -> FileAttributes {
        FileAttributes {
            permissions: mode,
            ..FileAttributes::default()
        }
    }

    #[test]
    fn join_inserts_exactly_one_slash() {
        assert_eq!(join("", "a"), "a");
        assert_eq!(join(".", "a"), "a");
        assert_eq!(join("/", "a"), "/a");
        assert_eq!(join("/srv", "a"), "/srv/a");
        assert_eq!(join("/srv/", "a"), "/srv/a");
        assert_eq!(join("rel/dir", "a.txt"), "rel/dir/a.txt");
    }

    #[test]
    fn basename_ignores_trailing_slashes() {
        assert_eq!(basename("/srv/www/index.html"), "index.html");
        assert_eq!(basename("/srv/www/"), "www");
        assert_eq!(basename("file"), "file");
        assert_eq!(basename("/"), "");
    }

    #[test]
    fn file_type_uses_full_mode_mask() {
        assert!(is_dir(&attrs(Some(0o040755))));
        assert!(!is_link(&attrs(Some(0o040755))));
        assert!(is_link(&attrs(Some(0o120777))));
        assert!(!is_dir(&attrs(Some(0o120777))));
        assert!(!is_dir(&attrs(Some(0o100644))));
        // Socket (0o140000) and block device (0o060000) share the directory
        // bit; they must not be treated as directories (or walked into).
        assert!(!is_dir(&attrs(Some(0o140755))));
        assert!(!is_dir(&attrs(Some(0o060660))));
        assert!(!is_dir(&attrs(None)));
        assert!(!is_link(&attrs(None)));
    }

    #[test]
    fn entry_maps_attributes_with_defaults() {
        let e = entry("a".into(), "/a".into(), &FileAttributes::default());
        assert_eq!((e.size, e.modified, e.permissions), (0, 0, None));
        assert!(!e.is_dir && !e.is_symlink);

        let meta = FileAttributes {
            size: Some(42),
            mtime: Some(1_700_000_000),
            permissions: Some(0o040700),
            ..FileAttributes::default()
        };
        let e = entry("d".into(), "/d".into(), &meta);
        assert_eq!(e.name, "d");
        assert_eq!(e.path, "/d");
        assert_eq!(e.size, 42);
        assert_eq!(e.modified, 1_700_000_000);
        assert_eq!(e.permissions, Some(0o040700));
        assert!(e.is_dir);
    }

    #[test]
    fn not_found_only_matches_no_such_file() {
        let status = |code| {
            SftpError::Status(Status {
                id: 1,
                status_code: code,
                error_message: String::new(),
                language_tag: String::new(),
            })
        };
        assert!(not_found(&status(StatusCode::NoSuchFile)));
        assert!(!not_found(&status(StatusCode::PermissionDenied)));
        assert!(!not_found(&SftpError::Timeout));
    }

    #[test]
    fn fail_formats_operation_context() {
        assert_eq!(fail("read", "EOF").to_string(), "sftp read failed: EOF");
    }
}
