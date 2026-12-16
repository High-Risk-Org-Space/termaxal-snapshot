// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

//! Platform install detection and "swap then restart" mechanics.
//!
//! * Unix (Linux CLI / AppImage, macOS CLI): a running executable's inode
//!   survives `rename(2)`, so the verified download is renamed over the
//!   installed file atomically; running processes keep the old version until
//!   restarted.
//! * Windows: a running `.exe` cannot be overwritten or deleted, but it *can*
//!   be renamed. Single files are swapped as `x.exe -> x.exe.old`, new ->
//!   `x.exe`; leftovers are removed on the next run. A GUI bundle (Flutter
//!   DLLs + data files, some mapped without delete-sharing) is swapped by
//!   [`apply_staged`], a helper the GUI launches right before it exits (the
//!   Squirrel/Velopack "Update.exe" pattern): wait for the GUI PID, move every
//!   staged file in with per-file rollback, relaunch.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};

pub const OLD_SUFFIX: &str = "old-update";

/// What `termaxal update` would replace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Install {
    /// The AppImage file this CLI was started from.
    AppImage(PathBuf),
    /// A standalone CLI executable.
    Cli(PathBuf),
    /// The CLI shipped inside a GUI bundle (Windows dir / macOS .app): updated
    /// together with the GUI, never on its own.
    GuiBundled(PathBuf),
}

impl Install {
    pub fn kind(&self) -> &'static str {
        match self {
            Install::AppImage(_) => "appimage",
            Install::Cli(_) => "cli",
            Install::GuiBundled(_) => "bundle",
        }
    }
    pub fn path(&self) -> &Path {
        match self {
            Install::AppImage(p) | Install::Cli(p) | Install::GuiBundled(p) => p,
        }
    }
}

pub fn detect() -> Result<Install> {
    let exe = std::env::current_exe().context("cannot locate the running executable")?;
    let exe = exe.canonicalize().unwrap_or(exe);
    // APPIMAGE is inherited by everything started from the AppImage (e.g. a
    // shell opened in the GUI), so only trust it when *this* binary lives in
    // the AppImage mount.
    if let (Some(img), Some(dir)) = (std::env::var_os("APPIMAGE"), std::env::var_os("APPDIR"))
        && exe.starts_with(Path::new(&dir))
    {
        return Ok(Install::AppImage(PathBuf::from(img)));
    }
    let dir = exe.parent().unwrap_or(Path::new("."));
    let gui_sibling = if cfg!(windows) {
        "termaxal_gui.exe"
    } else {
        "termaxal_gui"
    };
    if dir.join(gui_sibling).exists() || exe.to_string_lossy().contains(".app/Contents/MacOS/") {
        return Ok(Install::GuiBundled(exe));
    }
    Ok(Install::Cli(exe))
}

/// Sibling temp path on the same filesystem (so the final rename is atomic).
#[cfg_attr(not(test), allow(dead_code))]
pub fn staging_path(target: &Path) -> PathBuf {
    let name = target
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    target.with_file_name(format!(".{name}.download-{}", std::process::id()))
}

pub fn old_path(target: &Path) -> PathBuf {
    let name = target
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    target.with_file_name(format!("{name}.{OLD_SUFFIX}"))
}

/// Best-effort removal of the previous version left behind by a swap.
pub fn cleanup_old(target: &Path) {
    let _ = fs::remove_file(old_path(target));
}

/// Retry transient Windows sharing violations (antivirus, indexer) briefly.
fn rename_retry(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut last = None;
    for _ in 0..if cfg!(windows) { 10 } else { 1 } {
        match fs::rename(from, to) {
            Ok(()) => return Ok(()),
            Err(e) => last = Some(e),
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    Err(last.unwrap())
}

/// Moves a verified file over `target`, keeping the old one until it can be
/// deleted. Rolls back if the final move fails.
pub fn replace_file(new: &Path, target: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(new, fs::Permissions::from_mode(0o755))?;
        // rename(2) atomically replaces; the running inode stays valid.
        rename_retry(new, target)
            .with_context(|| format!("cannot replace {}", target.display()))?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let old = old_path(target);
        let _ = fs::remove_file(&old);
        let had_old = target.exists();
        if had_old {
            rename_retry(target, &old)
                .with_context(|| format!("cannot move the running {} aside", target.display()))?;
        }
        if let Err(e) = rename_retry(new, target) {
            if had_old {
                let _ = rename_retry(&old, target);
            }
            return Err(e).with_context(|| format!("cannot install {}", target.display()));
        }
        // Succeeds unless that old exe is still running; then the next run cleans it.
        let _ = fs::remove_file(&old);
        Ok(())
    }
}

fn files_under(root: &Path) -> Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for e in fs::read_dir(&dir).with_context(|| format!("cannot read {}", dir.display()))? {
            let e = e?;
            let ft = e.file_type()?;
            if ft.is_dir() {
                stack.push(e.path());
            } else if ft.is_file() {
                out.push(e.path().strip_prefix(root).unwrap().to_path_buf());
            }
            // Symlinks are skipped: a bundle never needs them on Windows and
            // following them could escape the staging dir.
        }
    }
    out.sort();
    Ok(out)
}

fn move_or_copy(from: &Path, to: &Path) -> std::io::Result<()> {
    match rename_retry(from, to) {
        Ok(()) => Ok(()),
        // Staging (%LOCALAPPDATA%) and install dir may be on different volumes.
        Err(_) => fs::copy(from, to).map(|_| ()),
    }
}

/// Merges `staged` into `install` file by file. Every replaced file is first
/// renamed to `<file>.old-update` (allowed even for running .exe/.dll), so any
/// failure rolls back to the exact previous tree.
pub fn swap_tree(staged: &Path, install: &Path) -> Result<usize> {
    let files = files_under(staged)?;
    if files.is_empty() {
        bail!("staged update in {} is empty", staged.display());
    }
    let mut done: Vec<(PathBuf, Option<PathBuf>)> = Vec::new();
    let result = (|| -> Result<()> {
        for rel in &files {
            let src = staged.join(rel);
            let dest = install.join(rel);
            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent)?;
            }
            let backup = if dest.exists() {
                let b = old_path(&dest);
                let _ = fs::remove_file(&b);
                rename_retry(&dest, &b)
                    .with_context(|| format!("cannot move {} aside", dest.display()))?;
                Some(b)
            } else {
                None
            };
            let moved = move_or_copy(&src, &dest);
            done.push((dest.clone(), backup));
            moved.with_context(|| format!("cannot install {}", dest.display()))?;
        }
        Ok(())
    })();

    if let Err(e) = result {
        for (dest, backup) in done.iter().rev() {
            let _ = fs::remove_file(dest);
            if let Some(b) = backup {
                let _ = rename_retry(b, dest);
            }
        }
        return Err(e.context("update rolled back; the previous version is intact"));
    }
    for (_, backup) in &done {
        if let Some(b) = backup {
            let _ = fs::remove_file(b); // in-use files are cleaned up next time
        }
    }
    Ok(files.len())
}

/// Removes `*.old-update` leftovers of an earlier swap (best effort).
pub fn cleanup_tree(install: &Path) {
    if let Ok(files) = files_under(install) {
        for rel in files {
            if rel.to_string_lossy().ends_with(&format!(".{OLD_SUFFIX}")) {
                let _ = fs::remove_file(install.join(rel));
            }
        }
    }
}

/// Waits for `pid` to exit. Returns false on timeout.
pub fn wait_for_exit(pid: u32, timeout: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if !process_alive(pid) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(150));
    }
    !process_alive(pid)
}

#[cfg(unix)]
fn process_alive(pid: u32) -> bool {
    // SAFETY: signal 0 only probes for existence/permission.
    let r = unsafe { libc::kill(pid as libc::pid_t, 0) };
    r == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

#[cfg(windows)]
fn process_alive(pid: u32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, WAIT_TIMEOUT};
    use windows_sys::Win32::System::Threading::{
        OpenProcess, PROCESS_SYNCHRONIZE, WaitForSingleObject,
    };
    // SAFETY: plain FFI; the handle is closed before returning.
    unsafe {
        let h = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        if h.is_null() {
            return false;
        }
        let r = WaitForSingleObject(h, 0);
        CloseHandle(h);
        r == WAIT_TIMEOUT
    }
}

#[cfg(not(any(unix, windows)))]
fn process_alive(_pid: u32) -> bool {
    false
}

/// Starts the updated app fully detached from this helper.
pub fn relaunch(exe: &Path) -> Result<()> {
    let mut cmd = std::process::Command::new(exe);
    if let Some(dir) = exe.parent() {
        cmd.current_dir(dir);
    }
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const DETACHED_PROCESS: u32 = 0x0000_0008;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        cmd.creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP);
    }
    cmd.spawn()
        .with_context(|| format!("cannot relaunch {}", exe.display()))?;
    Ok(())
}

/// Parameters of the post-exit helper (`termaxal update --apply-staged ...`).
pub struct StagedApply<'a> {
    pub staged: &'a Path,
    pub install_dir: &'a Path,
    pub wait_pid: Option<u32>,
    pub relaunch: Option<&'a str>,
}

pub fn apply_staged(p: StagedApply<'_>) -> Result<()> {
    if let Some(pid) = p.wait_pid
        && !wait_for_exit(pid, Duration::from_secs(60))
    {
        bail!("Termaxal (pid {pid}) did not exit within 60 s; update not applied");
    }
    if !p.install_dir.is_dir() {
        bail!("install dir {} does not exist", p.install_dir.display());
    }
    // Absolute paths: relaunch() changes the child's cwd to the install dir.
    let install_dir = &p.install_dir.canonicalize()?;
    let staged = &p.staged.canonicalize()?;
    let p = StagedApply {
        staged,
        install_dir,
        ..p
    };
    if let Some(r) = p.relaunch
        && (!super::manifest::is_safe_name(r) || !p.staged.join(r).is_file())
    {
        bail!("staged update does not contain {r}; refusing to apply");
    }
    cleanup_tree(p.install_dir);
    let n = swap_tree(p.staged, p.install_dir);
    // Relaunch whatever is installed now (new on success, old after rollback).
    if let Some(r) = p.relaunch {
        let _ = relaunch(&p.install_dir.join(r));
    }
    let n = n?;
    let _ = fs::remove_dir_all(p.staged);
    tracing_log(&format!(
        "applied {n} files from {} to {}",
        p.staged.display(),
        p.install_dir.display()
    ));
    Ok(())
}

/// Appends a line to `<log dir>/update.log` (the helper has no console).
pub fn tracing_log(line: &str) {
    use std::io::Write;
    let log = termaxal_core::paths::log_path().with_file_name("update.log");
    if let Some(d) = log.parent() {
        let _ = fs::create_dir_all(d);
    }
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&log) {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let _ = writeln!(f, "[{ts}] {line}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(p: &Path, s: &str) {
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, s).unwrap();
    }

    #[test]
    fn swap_tree_replaces_and_adds() {
        let t = tempfile::tempdir().unwrap();
        let (staged, install) = (t.path().join("staged"), t.path().join("install"));
        write(&install.join("termaxal_gui.exe"), "old-gui");
        write(&install.join("data/app.so"), "old-so");
        write(&install.join("keep.txt"), "keep");
        write(&staged.join("termaxal_gui.exe"), "new-gui");
        write(&staged.join("data/app.so"), "new-so");
        write(&staged.join("data/flutter_assets/new.bin"), "added");

        assert_eq!(swap_tree(&staged, &install).unwrap(), 3);
        assert_eq!(
            fs::read_to_string(install.join("termaxal_gui.exe")).unwrap(),
            "new-gui"
        );
        assert_eq!(
            fs::read_to_string(install.join("data/app.so")).unwrap(),
            "new-so"
        );
        assert_eq!(
            fs::read_to_string(install.join("data/flutter_assets/new.bin")).unwrap(),
            "added"
        );
        assert_eq!(
            fs::read_to_string(install.join("keep.txt")).unwrap(),
            "keep"
        );
        assert!(!old_path(&install.join("termaxal_gui.exe")).exists());
    }

    #[cfg(unix)]
    #[test]
    fn swap_tree_rolls_back_on_failure() {
        use std::os::unix::fs::PermissionsExt;
        let t = tempfile::tempdir().unwrap();
        let (staged, install) = (t.path().join("staged"), t.path().join("install"));
        write(&install.join("a.exe"), "old-a");
        write(&install.join("z/locked.dll"), "old-z");
        write(&staged.join("a.exe"), "new-a");
        write(&staged.join("z/locked.dll"), "new-z");
        // Make the second file impossible to move aside.
        fs::set_permissions(install.join("z"), fs::Permissions::from_mode(0o500)).unwrap();
        let err = swap_tree(&staged, &install);
        fs::set_permissions(install.join("z"), fs::Permissions::from_mode(0o700)).unwrap();
        if nix_is_root() {
            return; // root ignores the permission bits; nothing to assert
        }
        assert!(err.is_err());
        assert_eq!(fs::read_to_string(install.join("a.exe")).unwrap(), "old-a");
        assert_eq!(
            fs::read_to_string(install.join("z/locked.dll")).unwrap(),
            "old-z"
        );
    }

    #[cfg(unix)]
    fn nix_is_root() -> bool {
        // SAFETY: trivial libc getter.
        unsafe { libc::geteuid() == 0 }
    }

    #[test]
    fn apply_staged_refuses_missing_relaunch_target() {
        let t = tempfile::tempdir().unwrap();
        let (staged, install) = (t.path().join("staged"), t.path().join("install"));
        write(&staged.join("other.exe"), "x");
        write(&install.join("termaxal_gui.exe"), "old");
        let r = apply_staged(StagedApply {
            staged: &staged,
            install_dir: &install,
            wait_pid: None,
            relaunch: Some("termaxal_gui.exe"),
        });
        assert!(r.is_err());
        assert_eq!(
            fs::read_to_string(install.join("termaxal_gui.exe")).unwrap(),
            "old"
        );
    }

    #[test]
    fn replace_file_swaps_contents() {
        let t = tempfile::tempdir().unwrap();
        let target = t.path().join("termaxal");
        write(&target, "old");
        let new = staging_path(&target);
        write(&new, "new");
        replace_file(&new, &target).unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), "new");
        assert!(!new.exists());
    }

    #[test]
    fn staging_and_old_paths_are_hidden_siblings() {
        let t = Path::new("/opt/bin/termaxal");
        let st = staging_path(t);
        assert_eq!(st.parent(), t.parent());
        let n = st.file_name().unwrap().to_string_lossy().to_string();
        assert!(n.starts_with(".termaxal.download-"));
        assert_eq!(
            old_path(t),
            Path::new("/opt/bin").join(format!("termaxal.{OLD_SUFFIX}"))
        );
    }

    #[test]
    fn cleanup_old_and_cleanup_tree_remove_only_leftovers() {
        let d = tempfile::tempdir().unwrap();
        let target = d.path().join("termaxal");
        write(&target, "cur");
        write(&old_path(&target), "prev");
        cleanup_old(&target);
        assert!(target.exists());
        assert!(!old_path(&target).exists());

        let sub = d.path().join("lib");
        write(&sub.join("x.dll"), "x");
        write(&sub.join(format!("x.dll.{OLD_SUFFIX}")), "old");
        write(&d.path().join(format!("a.{OLD_SUFFIX}")), "old");
        cleanup_tree(d.path());
        assert!(sub.join("x.dll").exists());
        assert!(!sub.join(format!("x.dll.{OLD_SUFFIX}")).exists());
        assert!(!d.path().join(format!("a.{OLD_SUFFIX}")).exists());
        // Missing dir is not an error.
        cleanup_tree(&d.path().join("gone"));
    }

    #[test]
    fn swap_tree_rejects_empty_stage() {
        let s = tempfile::tempdir().unwrap();
        let i = tempfile::tempdir().unwrap();
        assert!(swap_tree(s.path(), i.path()).is_err());
    }
}
