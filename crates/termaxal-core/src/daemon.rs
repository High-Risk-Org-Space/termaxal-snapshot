//! Daemon lifecycle: single-instance lock, socket setup, serve, clean exit.

#[cfg(unix)]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;

use tokio::sync::Notify;
use tracing::{info, warn};

use crate::ipc::Dispatcher;
use crate::target::EngineConfig;
use crate::tunnel::Engine;
use crate::{Error, Result, paths};

pub struct DaemonOptions {
    pub socket: PathBuf,
    pub engine: EngineConfig,
}

impl Default for DaemonOptions {
    fn default() -> Self {
        Self {
            socket: paths::socket_path(),
            engine: EngineConfig::default(),
        }
    }
}

/// Run until `daemon.shutdown`, SIGINT or SIGTERM.
#[cfg(unix)]
pub async fn run(opts: DaemonOptions) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;

    let dir = opts
        .socket
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    paths::ensure_private_dir(dir)?;
    let _lock = InstanceLock::acquire(&opts.socket.with_extension("lock"))?;

    // We hold the lock, so any existing socket file is stale.
    let _ = std::fs::remove_file(&opts.socket);
    let listener = UnixListener::bind(&opts.socket)?;
    std::fs::set_permissions(&opts.socket, std::fs::Permissions::from_mode(0o600))?;
    info!(
        "termaxald {} listening on {}",
        crate::VERSION,
        crate::redact::redact_path(&opts.socket)
    );

    let engine = Engine::new(opts.engine);
    let shutdown = Arc::new(Notify::new());
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: opts.socket.display().to_string(),
        shutdown: shutdown.clone(),
    });

    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let me = paths::uid();
    loop {
        tokio::select! {
            r = listener.accept() => {
                let (stream, _) = match r {
                    Ok(x) => x,
                    Err(e) => { warn!("accept: {e}"); continue; }
                };
                // Defence in depth on top of the 0700 dir / 0600 socket.
                match stream.peer_cred() {
                    Ok(c) if c.uid() == me => {}
                    Ok(c) => { warn!("rejecting connection from uid {}", c.uid()); continue; }
                    Err(e) => { warn!("peer_cred failed: {e}"); continue; }
                }
                tokio::spawn(dispatcher.clone().serve_connection(stream));
            }
            _ = shutdown.notified() => { info!("shutdown requested"); break; }
            _ = tokio::signal::ctrl_c() => { info!("SIGINT"); break; }
            _ = sigterm.recv() => { info!("SIGTERM"); break; }
        }
    }
    engine.shutdown().await;
    let _ = std::fs::remove_file(&opts.socket);
    Ok(())
}

/// Run until `daemon.shutdown` or a console Ctrl-C / Ctrl-Break / close /
/// system-shutdown event.
///
/// Serves the same [`Dispatcher`] over a named pipe. Security model, mirroring
/// the Unix 0700 dir + 0600 socket + `peer_cred` check:
/// * the pipe's DACL admits only the current user's SID (the default DACL
///   would also let Everyone read);
/// * `first_pipe_instance` makes creation fail if the name already exists, which
///   is both the single-instance lock and a guard against a squatted name;
/// * `reject_remote_clients` refuses SMB connections from other machines;
/// * each accepted client's process owner is checked against our SID.
#[cfg(windows)]
pub async fn run(opts: DaemonOptions) -> Result<()> {
    use std::os::windows::io::AsRawHandle;
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};

    let pipe_name = opts.socket.as_os_str().to_owned();
    let pipe_display = opts.socket.display().to_string();
    let security = crate::win::PrivateSecurity::current_user()?;
    let create = |first: bool| -> std::io::Result<NamedPipeServer> {
        let mut o = ServerOptions::new();
        o.first_pipe_instance(first).reject_remote_clients(true);
        // SAFETY: `security` outlives every server instance created here and
        // points at a valid SECURITY_ATTRIBUTES.
        unsafe { o.create_with_security_attributes_raw(&pipe_name, security.as_ptr()) }
    };

    let mut server = create(true).map_err(|e| {
        if e.kind() == std::io::ErrorKind::PermissionDenied {
            Error::Other(format!(
                "another termaxald (or another process) already owns {pipe_display}"
            ))
        } else {
            Error::Io(e)
        }
    })?;
    info!(
        "termaxald {} listening on {}",
        crate::VERSION,
        crate::redact::redact_path_str(&pipe_display)
    );

    let engine = Engine::new(opts.engine);
    let shutdown = Arc::new(Notify::new());
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: pipe_display.clone(),
        shutdown: shutdown.clone(),
    });
    forward_console_signals(shutdown.clone());

    loop {
        tokio::select! {
            r = server.connect() => {
                // Hand the connected instance off and immediately open the
                // next one so there is always a listener for new clients.
                let next = create(false)?;
                let stream = std::mem::replace(&mut server, next);
                if let Err(e) = r {
                    warn!("pipe connect: {e}");
                    continue;
                }
                match crate::win::pipe_peer_is_current_user(stream.as_raw_handle(), true) {
                    Ok(true) => {}
                    Ok(false) => { warn!("rejecting pipe client running as another user"); continue; }
                    Err(e) => { warn!("pipe peer check failed: {e}"); continue; }
                }
                tokio::spawn(dispatcher.clone().serve_connection(stream));
            }
            _ = shutdown.notified() => { info!("shutdown requested"); break; }
            _ = tokio::signal::ctrl_c() => { info!("Ctrl-C"); break; }
        }
    }
    engine.shutdown().await;
    Ok(())
}

/// Console close / logoff / shutdown events become a graceful shutdown. When
/// detached (no console) registration may fail; `daemon.shutdown` still works.
#[cfg(windows)]
fn forward_console_signals(shutdown: Arc<Notify>) {
    use tokio::signal::windows as sig;
    if let Ok(mut s) = sig::ctrl_break() {
        let n = shutdown.clone();
        tokio::spawn(async move {
            s.recv().await;
            info!("Ctrl-Break");
            n.notify_one();
        });
    }
    if let Ok(mut s) = sig::ctrl_close() {
        let n = shutdown.clone();
        tokio::spawn(async move {
            s.recv().await;
            info!("console closed");
            n.notify_one();
        });
    }
    if let Ok(mut s) = sig::ctrl_shutdown() {
        let n = shutdown;
        tokio::spawn(async move {
            s.recv().await;
            info!("system shutdown");
            n.notify_one();
        });
    }
}

#[cfg(not(any(unix, windows)))]
pub async fn run(_opts: DaemonOptions) -> Result<()> {
    Err(Error::Unsupported(
        "termaxald IPC is not supported on this platform".into(),
    ))
}

/// Advisory `flock` held for the daemon's lifetime; released by the kernel
/// even if we crash, so it never goes stale.
#[cfg(unix)]
struct InstanceLock(#[allow(dead_code)] std::fs::File);

#[cfg(unix)]
impl InstanceLock {
    fn acquire(path: &Path) -> Result<Self> {
        use std::os::unix::io::AsRawFd;
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(path)?;
        // SAFETY: valid fd owned by `f` for the duration of the call.
        let rc = unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            return Err(Error::Other(format!(
                "another termaxald already owns {}",
                path.display()
            )));
        }
        Ok(Self(f))
    }
}

#[cfg(unix)]
static EMBEDDED_RUNNING: std::sync::Mutex<bool> = std::sync::Mutex::new(false);

/// Runs the daemon inside an embedded mobile host process (Android/iOS) without
/// registering process-wide Unix signal handlers (which belong to the host JVM/runtime).
#[cfg(unix)]
pub async fn run_embedded(
    opts: DaemonOptions,
    ready_tx: Option<std::sync::mpsc::SyncSender<std::result::Result<(), String>>>,
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;

    let setup = (|| -> Result<UnixListener> {
        let dir = opts
            .socket
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let _ = std::fs::create_dir_all(dir);
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        let _ = std::fs::remove_file(&opts.socket);
        let listener = UnixListener::bind(&opts.socket)?;
        let _ = std::fs::set_permissions(&opts.socket, std::fs::Permissions::from_mode(0o600));
        Ok(listener)
    })();

    let listener = match setup {
        Ok(l) => {
            if let Some(tx) = ready_tx {
                let _ = tx.send(Ok(()));
            }
            l
        }
        Err(e) => {
            if let Some(tx) = ready_tx {
                let _ = tx.send(Err(e.to_string()));
            }
            return Err(e);
        }
    };

    let engine = Engine::new(opts.engine);
    let shutdown = Arc::new(Notify::new());
    let dispatcher = Arc::new(Dispatcher {
        engine: engine.clone(),
        socket_display: opts.socket.display().to_string(),
        shutdown: shutdown.clone(),
    });

    let me = paths::uid();
    loop {
        tokio::select! {
            r = listener.accept() => {
                let (stream, _) = match r {
                    Ok(x) => x,
                    Err(e) => { warn!("accept: {e}"); continue; }
                };
                match stream.peer_cred() {
                    Ok(c) if c.uid() == me => {}
                    Ok(c) => { warn!("rejecting connection from uid {}", c.uid()); continue; }
                    Err(e) => { warn!("peer_cred failed: {e}"); continue; }
                }
                tokio::spawn(dispatcher.clone().serve_connection(stream));
            }
            _ = shutdown.notified() => {
                info!("embedded daemon shutdown requested");
                break;
            }
        }
    }
    engine.shutdown().await;
    let _ = std::fs::remove_file(&opts.socket);
    Ok(())
}

/// C-ABI entry point for starting the embedded Termaxal daemon in-process
/// via `dart:ffi`. The Flutter GUI calls this on Android; the symbol is also
/// intended for iOS, but that client path is not wired yet.
///
/// * `socket_path`: UTF-8 C string path for the local Unix socket (e.g. `<cacheDir>/termaxal/termaxald.sock`).
/// * `home_dir`: UTF-8 C string path for the writable app home dir (e.g. `<filesDir>`).
///
/// Blocks briefly until the Unix socket is bound and listening. Returns `0` on
/// success (or if already running), negative on error.
///
/// # Safety
///
/// `socket_path` and `home_dir` must each be either null (rejected with an
/// error code) or a valid pointer to a NUL-terminated C string that stays
/// alive and unmodified for the duration of this call.
#[cfg(unix)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn termaxal_embedded_daemon_start(
    socket_path: *const std::ffi::c_char,
    home_dir: *const std::ffi::c_char,
) -> i32 {
    if socket_path.is_null() || home_dir.is_null() {
        return -1;
    }
    let sock_str = match unsafe { std::ffi::CStr::from_ptr(socket_path) }.to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => return -2,
    };
    let home_str = match unsafe { std::ffi::CStr::from_ptr(home_dir) }.to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => return -3,
    };

    let sock_buf = PathBuf::from(&sock_str);
    let home_buf = PathBuf::from(&home_str);

    {
        let Ok(mut guard) = EMBEDDED_RUNNING.lock() else {
            return -4;
        };
        if *guard && sock_buf.exists() {
            return 0;
        }
        *guard = true;
    }

    let _ = std::fs::create_dir_all(home_buf.join(".ssh"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(
            home_buf.join(".ssh"),
            std::fs::Permissions::from_mode(0o700),
        );
    }
    crate::target::set_home_dir(home_buf.clone());
    paths::set_dir_overrides(
        sock_buf.parent().map(Path::to_path_buf),
        Some(home_buf.join(".config").join("termaxal")),
    );

    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
    let spawn_res = std::thread::Builder::new()
        .name("termaxal-embedded-daemon".into())
        .spawn(move || {
            let rt = match tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
            {
                Ok(r) => r,
                Err(e) => {
                    let _ = ready_tx.send(Err(e.to_string()));
                    if let Ok(mut g) = EMBEDDED_RUNNING.lock() {
                        *g = false;
                    }
                    return;
                }
            };
            let opts = DaemonOptions {
                socket: sock_buf,
                engine: EngineConfig::default(),
            };
            let _ = rt.block_on(run_embedded(opts, Some(ready_tx)));
            if let Ok(mut g) = EMBEDDED_RUNNING.lock() {
                *g = false;
            }
        });

    if spawn_res.is_err() {
        if let Ok(mut g) = EMBEDDED_RUNNING.lock() {
            *g = false;
        }
        return -5;
    }

    match ready_rx.recv_timeout(std::time::Duration::from_secs(5)) {
        Ok(Ok(())) => 0,
        _ => {
            if let Ok(mut g) = EMBEDDED_RUNNING.lock() {
                *g = false;
            }
            -6
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn instance_lock_is_exclusive_and_released_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("lock");
        let first = InstanceLock::acquire(&p).unwrap();
        let err = InstanceLock::acquire(&p)
            .err()
            .expect("second lock must fail");
        assert!(err.to_string().contains("another termaxald already owns"));
        drop(first);
        InstanceLock::acquire(&p).expect("lock free after drop");
    }

    #[test]
    fn instance_lock_fails_when_path_unopenable() {
        let dir = tempfile::tempdir().unwrap();
        assert!(InstanceLock::acquire(&dir.path().join("no/such/dir/lock")).is_err());
    }
}
