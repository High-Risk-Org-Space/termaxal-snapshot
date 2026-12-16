//! Filesystem locations. All overridable via environment for tests and
//! packaging.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

static RUNTIME_DIR_OVERRIDE: OnceLock<PathBuf> = OnceLock::new();
static CONFIG_DIR_OVERRIDE: OnceLock<PathBuf> = OnceLock::new();

/// Overrides runtime and config directories in embedded mode (Android/iOS).
pub fn set_dir_overrides(runtime: Option<PathBuf>, config: Option<PathBuf>) {
    if let Some(r) = runtime {
        let _ = RUNTIME_DIR_OVERRIDE.set(r);
    }
    if let Some(c) = config {
        let _ = CONFIG_DIR_OVERRIDE.set(c);
    }
}

/// Directory holding the socket and lock file. Must be private to the user.
///
/// `$TERMAXAL_RUNTIME_DIR` > `$XDG_RUNTIME_DIR/termaxal` > `$TMPDIR/termaxal-$UID`.
pub fn runtime_dir() -> PathBuf {
    if let Some(d) = RUNTIME_DIR_OVERRIDE.get() {
        return d.clone();
    }
    if let Some(d) = std::env::var_os("TERMAXAL_RUNTIME_DIR") {
        return PathBuf::from(d);
    }
    if let Some(d) = std::env::var_os("XDG_RUNTIME_DIR").filter(|d| !d.is_empty()) {
        return PathBuf::from(d).join("termaxal");
    }
    std::env::temp_dir().join(format!("termaxal-{}", uid()))
}

/// `$TERMAXAL_SOCKET` or `<runtime_dir>/termaxald.sock`.
///
/// On Windows this is a named pipe instead: `$TERMAXAL_SOCKET` or
/// `\\.\pipe\termaxald-<user SID>`. The name only avoids collisions between
/// users; access control is the pipe's DACL plus the peer-SID checks
/// (see `crate::win`).
pub fn socket_path() -> PathBuf {
    if let Some(p) = std::env::var_os("TERMAXAL_SOCKET").filter(|p| !p.is_empty()) {
        return PathBuf::from(p);
    }
    #[cfg(windows)]
    {
        let who = crate::win::current_user_sid()
            .or_else(|_| std::env::var("USERNAME"))
            .unwrap_or_else(|_| "default".into());
        PathBuf::from(format!(r"\\.\pipe\termaxald-{who}"))
    }
    #[cfg(not(windows))]
    {
        runtime_dir().join("termaxald.sock")
    }
}

/// `%APPDATA%` / `%LOCALAPPDATA%` (roaming / machine-local per-user data).
#[cfg(windows)]
fn windows_known_dir(var: &str) -> Option<PathBuf> {
    std::env::var_os(var)
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
}

/// Config directory for persistent user data: hosts, presets, vault.
/// `$TERMAXAL_CONFIG_DIR` > `$XDG_CONFIG_HOME/termaxal` > `~/.config/termaxal`.
/// On Windows: `$TERMAXAL_CONFIG_DIR` > `%APPDATA%\Termaxal`. The profile
/// directories carry a user-only ACL that new files inherit.
pub fn config_dir() -> PathBuf {
    if let Some(d) = CONFIG_DIR_OVERRIDE.get() {
        return d.clone();
    }
    if let Some(d) = std::env::var_os("TERMAXAL_CONFIG_DIR") {
        return PathBuf::from(d);
    }
    #[cfg(windows)]
    if let Some(d) = windows_known_dir("APPDATA") {
        return d.join("Termaxal");
    }
    if let Some(d) = std::env::var_os("XDG_CONFIG_HOME").filter(|d| !d.is_empty()) {
        return PathBuf::from(d).join("termaxal");
    }
    crate::target::home_dir()
        .map(|h| h.join(".config").join("termaxal"))
        .unwrap_or_else(|| std::env::temp_dir().join(format!("termaxal-{}-config", uid())))
}

/// `$TERMAXAL_VAULT` or `<config_dir>/vault.enc`.
pub fn vault_path() -> PathBuf {
    std::env::var_os("TERMAXAL_VAULT")
        .map(PathBuf::from)
        .unwrap_or_else(|| config_dir().join("vault.enc"))
}

/// Daemon log location when running detached.
/// On Windows: `%LOCALAPPDATA%\Termaxal\termaxald.log`.
pub fn log_path() -> PathBuf {
    #[cfg(windows)]
    if let Some(d) = windows_known_dir("LOCALAPPDATA") {
        return d.join("Termaxal").join("termaxald.log");
    }
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| crate::target::home_dir().map(|h| h.join(".local").join("state")))
        .unwrap_or_else(std::env::temp_dir);
    base.join("termaxal").join("termaxald.log")
}

#[cfg(unix)]
pub fn uid() -> u32 {
    // SAFETY: geteuid has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
}

#[cfg(not(unix))]
pub fn uid() -> u32 {
    0
}

/// Create `dir` as 0700, or verify an existing one is owned by us and not
/// group/world accessible (the socket's only access control on shared /tmp).
pub fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        match std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
        {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
        let meta = std::fs::symlink_metadata(dir)?;
        if !meta.is_dir() {
            return Err(io::Error::other(format!(
                "{} is not a directory",
                dir.display()
            )));
        }
        if meta.uid() != uid() {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("{} is owned by uid {}, not us", dir.display(), meta.uid()),
            ));
        }
        if meta.mode() & 0o077 != 0 {
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
        }
        Ok(())
    }
    #[cfg(not(unix))]
    {
        std::fs::create_dir_all(dir)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn mode(p: &Path) -> u32 {
        std::fs::metadata(p).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn creates_missing_dirs_as_0700() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path().join("a").join("b");
        ensure_private_dir(&d).unwrap();
        assert!(d.is_dir());
        assert_eq!(mode(&d), 0o700);
    }

    #[test]
    fn tightens_group_or_world_accessible_dir() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path().join("rt");
        std::fs::create_dir(&d).unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o755)).unwrap();
        ensure_private_dir(&d).unwrap();
        assert_eq!(mode(&d), 0o700);
        // Idempotent on an already-private dir.
        ensure_private_dir(&d).unwrap();
        assert_eq!(mode(&d), 0o700);
    }

    #[test]
    fn rejects_regular_file() {
        let t = tempfile::tempdir().unwrap();
        let f = t.path().join("file");
        std::fs::write(&f, b"x").unwrap();
        assert!(ensure_private_dir(&f).is_err());
    }

    #[test]
    fn rejects_symlink_to_dir() {
        let t = tempfile::tempdir().unwrap();
        let real = t.path().join("real");
        std::fs::create_dir(&real).unwrap();
        let link = t.path().join("link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let err = ensure_private_dir(&link).unwrap_err();
        assert!(err.to_string().contains("not a directory"), "{err}");
    }

    #[test]
    fn uid_matches_owner_of_new_files() {
        use std::os::unix::fs::MetadataExt;
        let t = tempfile::tempdir().unwrap();
        assert_eq!(std::fs::metadata(t.path()).unwrap().uid(), uid());
    }
}
