//! Persistent SSH shell sessions with terminal emulation buffer (tmux-lite).
//!
//! A shell session lives in `termaxald` across client disconnects, retains an
//! output ring buffer for instant reconnection/replay, supports live terminal
//! resizing (SIGWINCH), and multiplexes multiple concurrent viewers.

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::Instant;

use bytes::Bytes;
use russh::ChannelMsg;
use tokio::sync::{Mutex, broadcast, mpsc};
use tracing::{debug, info, warn};

use crate::error::{Error, Result};
use crate::protocol::{ShellInfo, ShellOpenParams, ShellOpenResult, TmuxPeer};
use crate::ssh::{ConnectOptions, SessionPool};
use crate::target::ResolvedTarget;

const RING_BUFFER_CAPACITY: usize = 128 * 1024; // 128 KB scrollback/screen buffer

static NEXT_SHELL_ID: AtomicU64 = AtomicU64::new(1);

const ALT_ENTER: [&[u8]; 3] = [b"\x1b[?1049h", b"\x1b[?1047h", b"\x1b[?47h"];
const ALT_EXIT: [&[u8]; 3] = [b"\x1b[?1049l", b"\x1b[?1047l", b"\x1b[?47l"];

fn find_sub(hay: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() || from > hay.len() - needle.len() {
        return None;
    }
    hay[from..]
        .windows(needle.len())
        .position(|w| w == needle)
        .map(|p| p + from)
}

fn rfind_sub(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if hay.len() < needle.len() {
        return None;
    }
    hay.windows(needle.len()).rposition(|w| w == needle)
}

/// Next alternate-screen toggle at/after `from`: (position, len, is_enter).
fn next_alt_toggle(buf: &[u8], from: usize) -> Option<(usize, usize, bool)> {
    let mut best: Option<(usize, usize, bool)> = None;
    for (set, enter) in [(&ALT_ENTER, true), (&ALT_EXIT, false)] {
        for pat in set.iter() {
            if let Some(p) = find_sub(buf, pat, from)
                && best.is_none_or(|b| p < b.0)
            {
                best = Some((p, pat.len(), enter));
            }
        }
    }
    best
}

/// In-band "the PTY is now COLS x ROWS" notice for stream clients that ask for it
/// (`shell.stream` with `size_events`). It is broadcast right after the resize is
/// applied, so it reaches a viewer before the repaint the resize triggers (tmux,
/// vim ...), letting the viewer resize its grid first instead of rendering that
/// repaint at the old size. Never stored in the replay buffer; filtered out for
/// clients that didn't ask (e.g. the CLI, whose real terminal would show it).
pub const SIZE_NOTICE_PREFIX: &[u8] = b"\x1b]7799;termaxal-size=";

/// A PTY resize request: columns, rows, and whether to broadcast a size notice.
pub type Resize = (u32, u32, bool);

pub fn size_notice(cols: u32, rows: u32) -> Vec<u8> {
    let mut v = SIZE_NOTICE_PREFIX.to_vec();
    v.extend_from_slice(format!("{cols}x{rows}\x07").as_bytes());
    v
}

/// Turn the raw output ring buffer into something safe to replay into a fresh
/// terminal emulator of arbitrary size:
///  * drops a partial leading line/escape when the ring has wrapped,
///  * removes completed alternate-screen sessions (the primary screen is restored
///    on exit, so their cursor-addressed paint is stale noise),
///  * if a full-screen app is still active, keeps only its session so it can repaint,
///  * otherwise starts after the last full-screen clear,
///  * drops terminal queries (see [`strip_queries`]).
///
/// Returns (bytes, in_alt_screen).
pub fn sanitize_replay(raw: &[u8], truncated: bool) -> (Vec<u8>, bool) {
    let mut buf: &[u8] = raw;
    if truncated && let Some(p) = buf.iter().position(|&b| b == b'\n') {
        buf = &buf[p + 1..];
    }

    // Walk alternate-screen toggles, collecting primary-screen segments.
    let mut primary: Vec<u8> = Vec::with_capacity(buf.len());
    let mut pos = 0usize;
    let mut alt_start: Option<usize> = None;
    while let Some((p, len, enter)) = next_alt_toggle(buf, pos) {
        if enter {
            if alt_start.is_none() {
                primary.extend_from_slice(&buf[pos..p]);
                alt_start = Some(p);
            }
        } else if alt_start.is_some() {
            alt_start = None;
        } else {
            primary.extend_from_slice(&buf[pos..p]);
        }
        pos = p + len;
    }

    if let Some(start) = alt_start {
        // Full-screen app currently active: replay only its session.
        return (strip_queries(&buf[start..]), true);
    }
    primary.extend_from_slice(&buf[pos..]);

    // Start after the last full clear so stale screens don't stack up.
    let mut out = primary;
    let mut cut: Option<usize> = None;
    for pat in [&b"\x1b[2J"[..], &b"\x1bc"[..]] {
        if let Some(p) = rfind_sub(&out, pat) {
            cut = Some(cut.map_or(p, |c| c.max(p)));
        }
    }
    if let Some(c) = cut {
        out.drain(..c);
    }
    (strip_queries(&out), false)
}

/// Removes requests for a reply from the terminal (device attributes, version,
/// cursor/status reports, colour and mode queries ...) from replayed output. The
/// app that asked stopped waiting long ago; a viewer answering the replayed query
/// would send the reply as typed input, e.g. "1;2c" into a shell under tmux.
/// Clipboard escapes (OSC 52) go too: a replay must not set the clipboard again.
pub fn strip_queries(buf: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(buf.len());
    let mut i = 0;
    while i < buf.len() {
        if buf[i] == 0x1b
            && i + 1 < buf.len()
            && let Some(len) = query_len(&buf[i..])
        {
            i += len;
            continue;
        }
        out.push(buf[i]);
        i += 1;
    }
    out
}

/// Length of the query sequence at the start of `s` (which starts with ESC), if
/// it is a complete one.
fn query_len(s: &[u8]) -> Option<usize> {
    match s[1] {
        b'[' => {
            let mut j = 2;
            while j < s.len() && (0x30..=0x3f).contains(&s[j]) {
                j += 1;
            }
            let params = &s[2..j];
            let inter_start = j;
            while j < s.len() && (0x20..=0x2f).contains(&s[j]) {
                j += 1;
            }
            let inter = &s[inter_start..j];
            let fin = *s.get(j)?;
            if !(0x40..=0x7e).contains(&fin) {
                return None;
            }
            let first: Option<u32> = std::str::from_utf8(params).ok().and_then(|p| {
                p.trim_start_matches(['?', '>', '='])
                    .split(';')
                    .next()?
                    .parse()
                    .ok()
            });
            let query = match (fin, inter) {
                (b'c', b"") => true,                     // DA1/DA2/DA3
                (b'q', b"") => params.starts_with(b">"), // XTVERSION
                (b'n', b"") => matches!(
                    first,
                    Some(5 | 6 | 15 | 25 | 26 | 53 | 55 | 56 | 62 | 63 | 75 | 85 | 996)
                ), // DSR
                (b'p', b"$") => true,                    // DECRQM
                (b'u', b"") => params == b"?",           // kitty keyboard flags
                (b't', b"") => matches!(first, Some(11 | 13 | 14 | 15 | 16 | 18 | 19 | 20 | 21)), // XTWINOPS reports
                _ => false,
            };
            query.then_some(j + 1)
        }
        b']' | b'P' => {
            // OSC / DCS, ended by BEL (OSC only) or ST.
            let mut j = 2;
            let end = loop {
                match s.get(j)? {
                    0x07 if s[1] == b']' => break j + 1,
                    0x1b if s.get(j + 1) == Some(&b'\\') => break j + 2,
                    0x1b => return None,
                    _ => j += 1,
                }
            };
            let body = &s[2..end - if s[end - 1] == 0x07 { 1 } else { 2 }];
            let query = if s[1] == b']' {
                // OSC 4;n;? / 10;? / 11;? / 12;? ...: a "?" as the last field.
                body.ends_with(b";?")
                    || body.windows(3).any(|w| w == b";?;")
                    || body.starts_with(b"52;")
            } else {
                body.starts_with(b"+q") || body.starts_with(b"$q") // XTGETTCAP, DECRQSS
            };
            query.then_some(end)
        }
        _ => None,
    }
}

pub struct ShellSession {
    pub id: u64,
    pub host: String,
    pub command: Option<String>,
    pub cols: Arc<AtomicUsize>,
    pub rows: Arc<AtomicUsize>,
    pub created_at: Instant,
    pub alive: Arc<AtomicBool>,
    pub attached_clients: Arc<AtomicUsize>,
    pub ring_buffer: Arc<Mutex<VecDeque<u8>>>,
    pub stdin_tx: mpsc::Sender<Vec<u8>>,
    pub resize_tx: mpsc::Sender<Resize>,
    pub kill_tx: mpsc::Sender<()>,
    pub broadcast_tx: broadcast::Sender<Vec<u8>>,
    /// Local Unix shells: a duplicate of the PTY master and the slave's device path
    /// (`/dev/pts/N`), used to look up a shared tmux session's other client.
    pub pty: Arc<std::sync::Mutex<Option<PtyHandle>>>,
    /// Last tmux peer lookup, so frequent `shell.list` polls don't spawn tmux each time.
    tmux_cache: std::sync::Mutex<Option<(Instant, Option<TmuxPeer>)>>,
}

#[cfg(unix)]
pub type PtyHandle = (std::os::fd::OwnedFd, String);
#[cfg(not(unix))]
pub type PtyHandle = ();

impl ShellSession {
    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Relaxed)
    }

    pub fn info(&self) -> ShellInfo {
        ShellInfo {
            id: self.id,
            host: self.host.clone(),
            command: self.command.clone(),
            cols: self.cols.load(Ordering::Relaxed) as u32,
            rows: self.rows.load(Ordering::Relaxed) as u32,
            uptime_secs: self.created_at.elapsed().as_secs(),
            alive: self.is_alive(),
            attached_clients: self.attached_clients.load(Ordering::Relaxed),
            tmux_peer: None,
        }
    }

    /// [`Self::info`] plus the tmux peer size (cached for about a second).
    pub async fn info_with_peer(&self) -> ShellInfo {
        let mut info = self.info();
        if info.alive {
            info.tmux_peer = self.tmux_peer().await;
        }
        info
    }

    async fn tmux_peer(&self) -> Option<TmuxPeer> {
        if let Some((at, peer)) = *self.tmux_cache.lock().unwrap()
            && at.elapsed() < std::time::Duration::from_millis(800)
        {
            return peer;
        }
        #[cfg(unix)]
        let peer = {
            let handle = self
                .pty
                .lock()
                .unwrap()
                .as_ref()
                .and_then(|(fd, tty)| Some((fd.try_clone().ok()?, tty.clone())));
            match handle {
                Some((fd, tty)) => crate::tmux_peer::peer_size(&fd, &tty).await,
                None => None,
            }
        };
        #[cfg(not(unix))]
        let peer = None;
        *self.tmux_cache.lock().unwrap() = Some((Instant::now(), peer));
        peer
    }

    pub async fn get_replay_buffer(&self) -> Vec<u8> {
        self.get_replay(true).await.0
    }

    /// Returns a sanitized replay of the output ring buffer plus whether the shell
    /// is currently inside a full-screen (alternate screen) application.
    /// See [`sanitize_replay`] for the cleanup rules.
    pub async fn get_replay(&self, _sanitize: bool) -> (Vec<u8>, bool) {
        let (raw, truncated) = {
            let lock = self.ring_buffer.lock().await;
            (
                lock.iter().copied().collect::<Vec<u8>>(),
                lock.len() >= RING_BUFFER_CAPACITY,
            )
        };
        sanitize_replay(&raw, truncated)
    }

    /// Nudge the remote PTY so a full-screen app (tmux, vim, htop...) repaints itself
    /// at the attached client's size. Linux only signals SIGWINCH on an actual change,
    /// so briefly shrink by one row, then restore.
    pub async fn force_redraw(&self) {
        let c = self.cols.load(Ordering::Relaxed) as u32;
        let r = self.rows.load(Ordering::Relaxed) as u32;
        if c == 0 || r < 2 {
            return;
        }
        // No size notices: the size ends up unchanged, and a viewer seeing the
        // intermediate one would take it for another terminal resizing the shell.
        let _ = self.resize_tx.send((c, r - 1, false)).await;
        let _ = self.resize_tx.send((c, r, false)).await;
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Vec<u8>> {
        self.broadcast_tx.subscribe()
    }
}

pub struct ShellManager {
    sessions: Arc<Mutex<HashMap<u64, Arc<ShellSession>>>>,
}

impl ShellManager {
    pub fn new() -> Self {
        Self {
            sessions: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub async fn open(
        &self,
        pool: &Arc<SessionPool>,
        target: &ResolvedTarget,
        opts: &ConnectOptions,
        params: ShellOpenParams,
    ) -> Result<ShellOpenResult> {
        let ssh_session = pool.get(target, opts).await?;
        let channel = ssh_session.channel_open_session().await?;

        channel
            .request_pty(true, &params.term, params.cols, params.rows, 0, 0, &[])
            .await
            .map_err(|e| Error::ChannelFailed {
                target: target.display(),
                reason: format!("failed to request PTY: {e}"),
            })?;

        if let Some(cmd) = &params.command {
            channel
                .exec(true, cmd.clone())
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: target.display(),
                    reason: format!("failed to exec command '{cmd}': {e}"),
                })?;
        } else {
            channel
                .request_shell(true)
                .await
                .map_err(|e| Error::ChannelFailed {
                    target: target.display(),
                    reason: format!("failed to request shell: {e}"),
                })?;
        }

        let shell_id = NEXT_SHELL_ID.fetch_add(1, Ordering::Relaxed);
        let ring_buffer = Arc::new(Mutex::new(VecDeque::with_capacity(RING_BUFFER_CAPACITY)));
        let (broadcast_tx, _) = broadcast::channel(512);
        let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(256);
        let (resize_tx, mut resize_rx) = mpsc::channel::<Resize>(32);
        let (kill_tx, mut kill_rx) = mpsc::channel::<()>(4);
        let alive = Arc::new(AtomicBool::new(true));
        let attached_clients = Arc::new(AtomicUsize::new(0));
        let cols = Arc::new(AtomicUsize::new(params.cols as usize));
        let rows = Arc::new(AtomicUsize::new(params.rows as usize));

        let session = Arc::new(ShellSession {
            id: shell_id,
            host: target.display(),
            command: params.command,
            cols: cols.clone(),
            rows: rows.clone(),
            created_at: Instant::now(),
            alive: alive.clone(),
            attached_clients,
            ring_buffer: ring_buffer.clone(),
            stdin_tx,
            resize_tx,
            kill_tx,
            broadcast_tx: broadcast_tx.clone(),
            pty: Arc::new(std::sync::Mutex::new(None)),
            tmux_cache: std::sync::Mutex::new(None),
        });

        self.sessions.lock().await.insert(shell_id, session);

        // Spawn the channel controller task that owns the `mut channel`.
        let mut ch = channel;
        let ring_buf = ring_buffer.clone();
        let bcast = broadcast_tx.clone();
        let is_alive = alive.clone();

        tokio::spawn(async move {
            debug!("shell {shell_id} loop started");
            loop {
                tokio::select! {
                    msg = ch.wait() => {
                        match msg {
                            Some(ChannelMsg::Data { data }) | Some(ChannelMsg::ExtendedData { data, .. }) => {
                                let slice = data.as_ref();
                                {
                                    let mut ring = ring_buf.lock().await;
                                    for &byte in slice {
                                        if ring.len() >= RING_BUFFER_CAPACITY {
                                            ring.pop_front();
                                        }
                                        ring.push_back(byte);
                                    }
                                }
                                let _ = bcast.send(slice.to_vec());
                            }
                            Some(ChannelMsg::Eof) | Some(ChannelMsg::Close) | None => {
                                debug!("shell {shell_id} received EOF/close");
                                break;
                            }
                            _ => {}
                        }
                    }
                    Some(input) = stdin_rx.recv() => {
                        if ch.data_bytes(Bytes::from(input)).await.is_err() {
                            break;
                        }
                    }
                    Some((c, r, notify)) = resize_rx.recv() => {
                        cols.store(c as usize, Ordering::Relaxed);
                        rows.store(r as usize, Ordering::Relaxed);
                        if let Err(e) = ch.window_change(c, r, 0, 0).await {
                            warn!("shell {shell_id} window_change failed: {e}");
                        }
                        if notify {
                            let _ = bcast.send(size_notice(c, r));
                        }
                    }
                    _ = kill_rx.recv() => {
                        info!("shell {shell_id} killed by user request");
                        let _ = ch.close().await;
                        break;
                    }
                }
            }
            is_alive.store(false, Ordering::Relaxed);
            debug!("shell {shell_id} loop finished");
        });

        Ok(ShellOpenResult {
            shell_id,
            host: target.display(),
            cols: params.cols,
            rows: params.rows,
        })
    }

    pub async fn open_local(&self, params: ShellOpenParams) -> Result<ShellOpenResult> {
        let shell_id = NEXT_SHELL_ID.fetch_add(1, Ordering::Relaxed);
        let ring_buffer = Arc::new(Mutex::new(VecDeque::with_capacity(RING_BUFFER_CAPACITY)));
        let (broadcast_tx, _) = broadcast::channel(512);
        // `mut` is only needed by the Unix PTY loop, which polls these in place.
        #[cfg_attr(not(unix), allow(unused_mut))]
        let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(256);
        #[cfg_attr(not(unix), allow(unused_mut))]
        let (resize_tx, mut resize_rx) = mpsc::channel::<Resize>(32);
        #[cfg_attr(not(unix), allow(unused_mut))]
        let (kill_tx, mut kill_rx) = mpsc::channel::<()>(4);
        let alive = Arc::new(AtomicBool::new(true));
        let attached_clients = Arc::new(AtomicUsize::new(0));
        let cols = Arc::new(AtomicUsize::new(params.cols as usize));
        let rows = Arc::new(AtomicUsize::new(params.rows as usize));

        let host_name = "local".to_string();
        let session = Arc::new(ShellSession {
            id: shell_id,
            host: host_name.clone(),
            command: params.command.clone(),
            cols: cols.clone(),
            rows: rows.clone(),
            created_at: Instant::now(),
            alive: alive.clone(),
            attached_clients,
            ring_buffer: ring_buffer.clone(),
            stdin_tx,
            resize_tx,
            kill_tx,
            broadcast_tx: broadcast_tx.clone(),
            pty: Arc::new(std::sync::Mutex::new(None)),
            tmux_cache: std::sync::Mutex::new(None),
        });

        let session_pty = session.pty.clone();
        self.sessions.lock().await.insert(shell_id, session);

        let ring_buf = ring_buffer.clone();
        let bcast = broadcast_tx.clone();
        let is_alive = alive.clone();
        let term_name = params.term.clone();
        let cmd_opt = params.command.clone();
        let init_cols = params.cols;
        let init_rows = params.rows;
        #[cfg_attr(not(unix), allow(unused_variables))]
        let pty_slot = session_pty;

        tokio::spawn(async move {
            debug!("local shell {shell_id} spawning");
            #[cfg(unix)]
            {
                use std::os::fd::{AsRawFd, FromRawFd};

                let mut master: libc::c_int = 0;
                let mut slave: libc::c_int = 0;
                let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
                ws.ws_col = init_cols as libc::c_ushort;
                ws.ws_row = init_rows as libc::c_ushort;

                let res = unsafe {
                    libc::openpty(
                        &mut master,
                        &mut slave,
                        std::ptr::null_mut(),
                        std::ptr::null_mut(),
                        // `*mut` on Apple/BSD, `*const` on Linux: a raw mut
                        // pointer coerces to both.
                        &raw mut ws,
                    )
                };

                if res != 0 {
                    warn!(
                        "failed to openpty for local shell {shell_id}: {}",
                        std::io::Error::last_os_error()
                    );
                    is_alive.store(false, Ordering::Relaxed);
                    return;
                }

                // Set non-blocking on master FD
                unsafe {
                    let flags = libc::fcntl(master, libc::F_GETFL, 0);
                    libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK);
                }

                // The slave's device path identifies this shell's tmux client in
                // `tmux list-clients` (see tmux_peer).
                let tty_path = {
                    let mut buf = [0 as libc::c_char; 256];
                    let r = unsafe { libc::ttyname_r(slave, buf.as_mut_ptr(), buf.len()) };
                    (r == 0).then(|| {
                        unsafe { std::ffi::CStr::from_ptr(buf.as_ptr()) }
                            .to_string_lossy()
                            .into_owned()
                    })
                };

                let slave_file = unsafe { std::fs::File::from_raw_fd(slave) };
                let slave_out = match slave_file.try_clone() {
                    Ok(f) => f,
                    Err(e) => {
                        warn!("slave try_clone failed: {e}");
                        unsafe { libc::close(master) };
                        is_alive.store(false, Ordering::Relaxed);
                        return;
                    }
                };
                let slave_err = match slave_file.try_clone() {
                    Ok(f) => f,
                    Err(e) => {
                        warn!("slave try_clone failed: {e}");
                        unsafe { libc::close(master) };
                        is_alive.store(false, Ordering::Relaxed);
                        return;
                    }
                };

                let default_shell =
                    std::env::var("SHELL").unwrap_or_else(|_| "/bin/bash".to_string());
                let shell_bin = if std::path::Path::new(&default_shell).exists() {
                    default_shell
                } else if std::path::Path::new("/bin/sh").exists() {
                    "/bin/sh".to_string()
                } else {
                    "/system/bin/sh".to_string()
                };

                let mut cmd = if let Some(custom_cmd) = cmd_opt {
                    let mut c = tokio::process::Command::new(&shell_bin);
                    c.args(["-c", &custom_cmd]);
                    c
                } else {
                    let mut c = tokio::process::Command::new(&shell_bin);
                    if !cfg!(target_os = "android") {
                        c.arg("-l"); // login shell
                    }
                    c
                };

                if let Some(home) = crate::target::home_dir()
                    && home.is_dir()
                {
                    cmd.env("HOME", &home).current_dir(&home);
                }

                cmd.stdin(std::process::Stdio::from(slave_file))
                    .stdout(std::process::Stdio::from(slave_out))
                    .stderr(std::process::Stdio::from(slave_err))
                    .env("TERM", term_name)
                    .env("COLORTERM", "truecolor");

                // Make the PTY the shell's controlling terminal in a new session.
                // Without it the PTY has no foreground process group, so TIOCSWINSZ
                // raises no SIGWINCH (tmux/vim never learn about resizes and keep
                // painting at the old size) and Ctrl-C/Ctrl-Z reach nobody.
                // SAFETY: only async-signal-safe libc calls between fork and exec.
                unsafe {
                    cmd.pre_exec(|| {
                        if libc::setsid() == -1 {
                            return Err(std::io::Error::last_os_error());
                        }
                        if libc::ioctl(0, libc::TIOCSCTTY as _, 0) == -1 {
                            return Err(std::io::Error::last_os_error());
                        }
                        Ok(())
                    });
                }

                let mut child = match cmd.spawn() {
                    Ok(c) => c,
                    Err(e) => {
                        warn!("failed to spawn local shell {shell_id}: {e}");
                        unsafe { libc::close(master) };
                        is_alive.store(false, Ordering::Relaxed);
                        return;
                    }
                };

                let owned_master = unsafe { std::os::fd::OwnedFd::from_raw_fd(master) };
                let async_fd = match unsafe { tokio::io::unix::AsyncFd::register(owned_master) } {
                    Ok(fd) => fd,
                    Err(e) => {
                        warn!("failed to wrap master FD in AsyncFd: {e}");
                        let _ = child.kill().await;
                        is_alive.store(false, Ordering::Relaxed);
                        return;
                    }
                };
                let m_fd = async_fd.get_ref().as_raw_fd();
                if let (Some(tty), Ok(dup)) = (tty_path, async_fd.get_ref().try_clone()) {
                    *pty_slot.lock().unwrap() = Some((dup, tty));
                }

                loop {
                    tokio::select! {
                        read_res = async_fd.readable() => {
                            match read_res {
                                Ok(mut guard) => {
                                    let mut buf = [0u8; 4096];
                                    let n = unsafe {
                                        libc::read(m_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len())
                                    };
                                    if n > 0 {
                                        let slice = &buf[..n as usize];
                                        {
                                            let mut ring = ring_buf.lock().await;
                                            for &byte in slice {
                                                if ring.len() >= RING_BUFFER_CAPACITY {
                                                    ring.pop_front();
                                                }
                                                ring.push_back(byte);
                                            }
                                        }
                                        let _ = bcast.send(slice.to_vec());
                                        guard.clear_ready();
                                    } else if n == 0 {
                                        debug!("local shell {shell_id} master FD EOF");
                                        break;
                                    } else {
                                        let err = std::io::Error::last_os_error();
                                        if err.raw_os_error() != Some(libc::EAGAIN) {
                                            debug!("local shell {shell_id} master FD error: {err}");
                                            break;
                                        }
                                        guard.clear_ready();
                                    }
                                }
                                Err(_) => break,
                            }
                        }
                        Some(input) = stdin_rx.recv() => {
                            let mut written = 0;
                            while written < input.len() {
                                let n = unsafe {
                                    libc::write(
                                        m_fd,
                                        input[written..].as_ptr() as *const libc::c_void,
                                        input.len() - written,
                                    )
                                };
                                if n > 0 {
                                    written += n as usize;
                                } else {
                                    break;
                                }
                            }
                        }
                        Some((c, r, notify)) = resize_rx.recv() => {
                            cols.store(c as usize, Ordering::Relaxed);
                            rows.store(r as usize, Ordering::Relaxed);
                            let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
                            ws.ws_col = c as libc::c_ushort;
                            ws.ws_row = r as libc::c_ushort;
                            unsafe {
                                libc::ioctl(m_fd, libc::TIOCSWINSZ, &ws);
                            }
                            if notify {
                                let _ = bcast.send(size_notice(c, r));
                            }
                        }
                        _ = kill_rx.recv() => {
                            info!("local shell {shell_id} killed by user request");
                            let _ = child.kill().await;
                            break;
                        }
                        status = child.wait() => {
                            debug!("local shell {shell_id} child exited: {status:?}");
                            break;
                        }
                    }
                }
                *pty_slot.lock().unwrap() = None;
            }
            #[cfg(windows)]
            {
                conpty::run(conpty::LocalShell {
                    shell_id,
                    ring_buf,
                    bcast,
                    cols,
                    rows,
                    stdin_rx,
                    resize_rx,
                    kill_rx,
                    term_name,
                    command: cmd_opt,
                    init_cols,
                    init_rows,
                })
                .await;
            }
            #[cfg(not(any(unix, windows)))]
            {
                let _ = (
                    ring_buf, bcast, stdin_rx, resize_rx, kill_rx, term_name, cmd_opt, init_cols,
                    init_rows,
                );
                warn!("Local PTY is not supported on this platform");
            }

            is_alive.store(false, Ordering::Relaxed);
            debug!("local shell {shell_id} loop finished");
        });

        Ok(ShellOpenResult {
            shell_id,
            host: host_name,
            cols: params.cols,
            rows: params.rows,
        })
    }

    pub async fn get(&self, id: u64) -> Option<Arc<ShellSession>> {
        self.sessions.lock().await.get(&id).cloned()
    }

    pub async fn find_by_host(&self, host: &str) -> Option<Arc<ShellSession>> {
        let lock = self.sessions.lock().await;
        lock.values()
            .find(|s| s.is_alive() && (s.host == host || s.host.starts_with(host)))
            .cloned()
    }

    pub async fn list(&self) -> Vec<ShellInfo> {
        let lock = self.sessions.lock().await;
        let sessions: Vec<Arc<ShellSession>> = lock.values().cloned().collect();
        drop(lock);
        let mut list = Vec::with_capacity(sessions.len());
        for s in sessions {
            list.push(s.info_with_peer().await);
        }
        list.sort_by_key(|s| s.id);
        list
    }

    pub async fn resize(&self, id: u64, cols: u32, rows: u32) -> Result<()> {
        let session = self
            .get(id)
            .await
            .ok_or_else(|| Error::InvalidParams(format!("shell {id} not found")))?;
        if !session.is_alive() {
            return Err(Error::InvalidParams(format!(
                "shell {id} is no longer active"
            )));
        }
        session.cols.store(cols as usize, Ordering::Relaxed);
        session.rows.store(rows as usize, Ordering::Relaxed);
        let _ = session.resize_tx.send((cols, rows, true)).await;
        Ok(())
    }

    pub async fn kill(&self, id: u64) -> Result<()> {
        let session = self
            .get(id)
            .await
            .ok_or_else(|| Error::InvalidParams(format!("shell {id} not found")))?;
        let _ = session.kill_tx.send(()).await;
        session.alive.store(false, Ordering::Relaxed);
        Ok(())
    }
}

impl Default for ShellManager {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod replay_tests {
    use super::{sanitize_replay, strip_queries};

    #[test]
    fn replay_drops_terminal_queries() {
        assert_eq!(strip_queries(b"x\x1b]52;c;aGk=\x07y"), b"xy");
        let raw = b"a\x1b[c\x1b[>c\x1b[>q\x1b]10;?\x07\x1b]11;?\x1b\\\x1b[6n\x1bP+q544e\x1b\\\x1b[?2026$p\x1b[?ub";
        assert_eq!(strip_queries(raw), b"ab");
        // Ordinary output stays, including look-alikes and unfinished sequences.
        let keep = b"\x1b[31mred\x1b[0m\x1b[2J\x1b[5;1H\x1b]0;title\x07\x1b]8;;http://x\x1b\\\x1b[>1u\x1b[?1049h\x1b[8;24;80t\x1b[";
        assert_eq!(strip_queries(keep), keep.to_vec());
        let (out, alt) = sanitize_replay(b"$ tmux\r\n\x1b[?1049h\x1b[c\x1b[Hstatus", false);
        assert!(alt);
        assert_eq!(out, b"\x1b[?1049h\x1b[Hstatus");
    }

    #[test]
    fn drops_finished_alt_screen_sessions() {
        let raw = b"$ ls\r\nfile\r\n\x1b[?1049h\x1b[Hvim junk\x1b[?1049l$ ";
        let (out, alt) = sanitize_replay(raw, false);
        assert!(!alt);
        assert_eq!(out, b"$ ls\r\nfile\r\n$ ");
    }

    #[test]
    fn keeps_active_alt_screen_only() {
        let raw = b"$ tmux\r\n\x1b[?1049h\x1b[Hstatus";
        let (out, alt) = sanitize_replay(raw, false);
        assert!(alt);
        assert!(out.starts_with(b"\x1b[?1049h"));
        assert!(!out.windows(5).any(|w| w == b"$ tmu"));
    }

    #[test]
    fn starts_after_last_clear_and_trims_partial_line() {
        let (out, _) = sanitize_replay(b"old\r\nold2\x1b[2Jnew", false);
        assert_eq!(out, b"\x1b[2Jnew");
        let (out, _) = sanitize_replay(b"31mjunk\nreal\r\n", true);
        assert_eq!(out, b"real\r\n");
    }
    #[test]
    fn substring_search_bounds() {
        use super::{find_sub, rfind_sub};
        assert_eq!(find_sub(b"abcabc", b"bc", 0), Some(1));
        assert_eq!(find_sub(b"abcabc", b"bc", 2), Some(4));
        assert_eq!(find_sub(b"abcabc", b"bc", 5), None);
        assert_eq!(find_sub(b"abc", b"abc", 0), Some(0));
        assert_eq!(find_sub(b"ab", b"abc", 0), None);
        assert_eq!(find_sub(b"abc", b"", 0), None);
        assert_eq!(find_sub(b"abc", b"c", 99), None);
        assert_eq!(rfind_sub(b"abcabc", b"bc"), Some(4));
        assert_eq!(rfind_sub(b"ab", b"abc"), None);
        assert_eq!(rfind_sub(b"xyz", b"q"), None);
    }

    #[test]
    fn next_alt_toggle_picks_earliest_of_all_variants() {
        use super::next_alt_toggle;
        let buf = b"..\x1b[?47h..\x1b[?1049l..";
        assert_eq!(next_alt_toggle(buf, 0), Some((2, 6, true)));
        assert_eq!(next_alt_toggle(buf, 3), Some((10, 8, false)));
        assert_eq!(next_alt_toggle(buf, 11), None);
        assert_eq!(next_alt_toggle(b"plain", 0), None);
    }

    #[test]
    fn size_notice_format() {
        assert_eq!(
            super::size_notice(120, 40),
            b"\x1b]7799;termaxal-size=120x40\x07".to_vec()
        );
        assert!(super::size_notice(1, 1).starts_with(super::SIZE_NOTICE_PREFIX));
    }

    #[test]
    fn alt_screen_variants_and_unbalanced_toggles() {
        // 1047/47 variants behave like 1049.
        let (out, alt) =
            sanitize_replay(b"a\x1b[?1047hjunk\x1b[?1047lb\x1b[?47hx\x1b[?47lc", false);
        assert!(!alt);
        assert_eq!(out, b"abc");
        // A second enter while already in alt screen keeps the first start.
        let (out, alt) = sanitize_replay(b"p\x1b[?1049hA\x1b[?1049hB", false);
        assert!(alt);
        assert_eq!(out, b"\x1b[?1049hA\x1b[?1049hB");
        // A stray exit with no matching enter is dropped, text around it kept.
        let (out, alt) = sanitize_replay(b"x\x1b[?1049ly", false);
        assert!(!alt);
        assert_eq!(out, b"xy");
    }

    #[test]
    fn full_reset_also_counts_as_clear() {
        let (out, _) = sanitize_replay(b"old\x1b[2Jmid\x1bcnew", false);
        assert_eq!(out, b"\x1bcnew");
    }

    #[test]
    fn truncated_without_newline_keeps_everything() {
        let (out, _) = sanitize_replay(b"no newline here", true);
        assert_eq!(out, b"no newline here");
    }

    #[test]
    fn dsr_and_window_reports_are_queries_only_for_report_codes() {
        assert_eq!(strip_queries(b"a\x1b[5nb\x1b[?6nc"), b"abc");
        assert_eq!(strip_queries(b"\x1b[14t\x1b[18t"), b"");
        // Non-report DSR/XTWINOPS (e.g. resize 8;rows;cols) are kept.
        let keep = b"\x1b[0n\x1b[8;24;80t\x1b[q";
        assert_eq!(strip_queries(keep), keep.to_vec());
        // Lone trailing ESC is kept as-is.
        assert_eq!(strip_queries(b"x\x1b"), b"x\x1b");
    }
}

/// Local shells on native Windows via ConPTY (Windows 10 1809+), using
/// wezterm's `portable-pty`. ConPTY handles are blocking, so a reader thread
/// and a writer thread bridge them to the same async loop shape as the Unix
/// PTY: output → ring buffer + broadcast; stdin/resize/kill from channels.
#[cfg(windows)]
mod conpty {
    use std::collections::VecDeque;
    use std::io::{Read, Write};
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use portable_pty::{CommandBuilder, PtySize, native_pty_system};
    use tokio::sync::{Mutex, broadcast, mpsc};
    use tracing::{debug, info, warn};

    use super::RING_BUFFER_CAPACITY;

    pub(super) struct LocalShell {
        pub shell_id: u64,
        pub ring_buf: Arc<Mutex<VecDeque<u8>>>,
        pub bcast: broadcast::Sender<Vec<u8>>,
        pub cols: Arc<AtomicUsize>,
        pub rows: Arc<AtomicUsize>,
        pub stdin_rx: mpsc::Receiver<Vec<u8>>,
        pub resize_rx: mpsc::Receiver<super::Resize>,
        pub kill_rx: mpsc::Receiver<()>,
        pub term_name: String,
        pub command: Option<String>,
        pub init_cols: u32,
        pub init_rows: u32,
    }

    fn size(cols: u32, rows: u32) -> PtySize {
        PtySize {
            rows: rows.clamp(1, u16::MAX as u32) as u16,
            cols: cols.clamp(1, u16::MAX as u32) as u16,
            pixel_width: 0,
            pixel_height: 0,
        }
    }

    fn find_on_path(exe: &str) -> Option<PathBuf> {
        std::env::split_paths(&std::env::var_os("PATH")?)
            .map(|d| d.join(exe))
            .find(|p| p.is_file())
    }

    /// `$TERMAXAL_SHELL` > PowerShell 7 (`pwsh.exe`) > Windows PowerShell 5.1
    /// (ships with every Windows) > `%COMSPEC%` (cmd.exe).
    fn default_shell() -> PathBuf {
        if let Some(s) = std::env::var_os("TERMAXAL_SHELL").filter(|s| !s.is_empty()) {
            return PathBuf::from(s);
        }
        if let Some(p) = find_on_path("pwsh.exe") {
            return p;
        }
        let root = std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into());
        let ps = Path::new(&root).join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
        if ps.is_file() {
            return ps;
        }
        std::env::var_os("COMSPEC")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("cmd.exe"))
    }

    fn build_command(shell: &Path, command: Option<&str>, term: &str) -> CommandBuilder {
        let name = shell
            .file_stem()
            .map(|s| s.to_string_lossy().to_ascii_lowercase())
            .unwrap_or_default();
        let is_powershell = name == "pwsh" || name == "powershell";
        let is_cmd = name == "cmd";
        let mut cmd = CommandBuilder::new(shell);
        match (command, is_powershell, is_cmd) {
            (Some(c), true, _) => cmd.args(["-NoLogo", "-Command", c]),
            (Some(c), _, true) => cmd.args(["/C", c]),
            (Some(c), _, _) => cmd.args(["-c", c]), // e.g. bash.exe / Git Bash
            (None, true, _) => cmd.arg("-NoLogo"),
            (None, _, _) => {}
        }
        // The daemon's cwd is wherever it was spawned (often System32).
        if let Some(home) = crate::target::home_dir() {
            cmd.cwd(home);
        }
        cmd.env("TERM", term);
        cmd.env("COLORTERM", "truecolor");
        cmd
    }

    async fn push_output(
        ring_buf: &Mutex<VecDeque<u8>>,
        bcast: &broadcast::Sender<Vec<u8>>,
        chunk: Vec<u8>,
    ) {
        {
            let mut ring = ring_buf.lock().await;
            for &byte in &chunk {
                if ring.len() >= RING_BUFFER_CAPACITY {
                    ring.pop_front();
                }
                ring.push_back(byte);
            }
        }
        let _ = bcast.send(chunk);
    }

    pub(super) async fn run(mut s: LocalShell) {
        let shell_id = s.shell_id;
        let pair = match native_pty_system().openpty(size(s.init_cols, s.init_rows)) {
            Ok(p) => p,
            Err(e) => {
                warn!("failed to create ConPTY for local shell {shell_id}: {e}");
                return;
            }
        };
        let shell = default_shell();
        let cmd = build_command(&shell, s.command.as_deref(), &s.term_name);
        let mut child = match pair.slave.spawn_command(cmd) {
            Ok(c) => c,
            Err(e) => {
                warn!(
                    "failed to spawn local shell {shell_id} ({}): {e}",
                    shell.display()
                );
                return;
            }
        };
        drop(pair.slave);
        debug!("local shell {shell_id} running {}", shell.display());

        let master = pair.master;
        let (mut reader, mut writer) = match (master.try_clone_reader(), master.take_writer()) {
            (Ok(r), Ok(w)) => (r, w),
            (Err(e), _) | (_, Err(e)) => {
                warn!("ConPTY pipe setup failed for local shell {shell_id}: {e}");
                let _ = child.kill();
                return;
            }
        };

        // Reader thread: blocking ConPTY output -> async loop.
        let (out_tx, mut out_rx) = mpsc::channel::<Vec<u8>>(64);
        std::thread::spawn(move || {
            let mut buf = [0u8; 8192];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if out_tx.blocking_send(buf[..n].to_vec()).is_err() {
                            break;
                        }
                    }
                }
            }
        });

        // Writer thread: keystrokes -> ConPTY input (a write can block when
        // the console input buffer is full; keep that off the runtime).
        let (in_tx, in_rx) = std::sync::mpsc::channel::<Vec<u8>>();
        std::thread::spawn(move || {
            while let Ok(data) = in_rx.recv() {
                if writer
                    .write_all(&data)
                    .and_then(|_| writer.flush())
                    .is_err()
                {
                    break;
                }
            }
        });

        // Waiter thread: child exit -> async loop.
        let mut killer = child.clone_killer();
        let (exit_tx, mut exit_rx) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            let status = child.wait();
            let _ = exit_tx.send(status);
        });

        loop {
            tokio::select! {
                Some(chunk) = out_rx.recv() => push_output(&s.ring_buf, &s.bcast, chunk).await,
                Some(input) = s.stdin_rx.recv() => {
                    if in_tx.send(input).is_err() {
                        break;
                    }
                }
                Some((c, r, notify)) = s.resize_rx.recv() => {
                    s.cols.store(c as usize, Ordering::Relaxed);
                    s.rows.store(r as usize, Ordering::Relaxed);
                    if let Err(e) = master.resize(size(c, r)) {
                        debug!("local shell {shell_id} resize failed: {e}");
                    }
                    if notify {
                        let _ = s.bcast.send(super::size_notice(c, r));
                    }
                }
                _ = s.kill_rx.recv() => {
                    info!("local shell {shell_id} killed by user request");
                    let _ = killer.kill();
                    break;
                }
                status = &mut exit_rx => {
                    debug!("local shell {shell_id} child exited: {status:?}");
                    break;
                }
            }
        }

        // Closing the pseudoconsole flushes its last output and then breaks the
        // output pipe, ending the reader thread. ClosePseudoConsole can block, so
        // do it off the runtime, then drain what is left (bounded).
        drop(in_tx);
        let _ = tokio::task::spawn_blocking(move || drop(master)).await;
        let drain = async {
            while let Some(chunk) = out_rx.recv().await {
                push_output(&s.ring_buf, &s.bcast, chunk).await;
            }
        };
        let _ = tokio::time::timeout(Duration::from_secs(2), drain).await;
    }
}
