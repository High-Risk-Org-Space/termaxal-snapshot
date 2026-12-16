//! Throwaway SSH server for tests and local development (no system sshd needed).
//!
//! * Public-key authentication against a fixed list of keys (any user name).
//! * An SFTP subsystem backed by a real folder: the client sees that folder as
//!   `/` (and as its home directory), with real sizes, modes, times, symlinks
//!   and error codes, so file-manager features can be tested end to end.
//! * Reads can be capped per request ([`Options::max_read`]) the way real
//!   servers cap them (OpenSSH: 255 KiB), so clients must handle short reads.
//! * `direct-tcpip` (`ssh -L`) forwarding.
//! * Optionally ([`Options::allow_shell`]) an interactive shell channel: a
//!   minimal line discipline (echo, backspace, Ctrl-C/Ctrl-D) that runs each
//!   entered line with `sh -c` in the root folder, so terminal flows can be
//!   tested end to end. Off by default; never enable it beyond a throwaway
//!   test server bound to loopback.
//!
//! Paths never leave the root: `..` stops at `/`. A symlink's target is stored
//! as given, though, so following an absolute link reaches the real file system;
//! don't point it at a folder you care about.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use russh::keys::{Algorithm, PrivateKey, PublicKey};
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session, VerifiedPublicKey};
use russh::{Channel, ChannelId};
use russh_sftp::protocol::{
    Attrs, Data, File, FileAttributes, Handle, Name, OpenFlags, Status, StatusCode, Version,
};
use russh_sftp::server::StatusReply;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;

pub use russh::keys;

/// How the server is set up.
pub struct Options {
    /// The folder the SFTP subsystem serves as `/`.
    pub root: PathBuf,
    /// Keys allowed to log in.
    pub authorized: Vec<PublicKey>,
    /// Optional password accepted for password authentication (for testing key setup).
    pub password: Option<String>,
    /// Host key; a fresh Ed25519 key when `None`.
    pub host_key: Option<PrivateKey>,
    /// Address to listen on (port 0 picks a free one).
    pub bind: SocketAddr,
    /// Most bytes returned by one SFTP read (`None`: what the client asks for).
    pub max_read: Option<usize>,
    /// Allow SSH `exec` requests (runs `sh -c <cmd>` with `HOME=root`, disabled by default).
    pub allow_exec: bool,
    /// Allow PTY + interactive shell requests (disabled by default). Each line
    /// runs with `sh -c` and `HOME=root`, like `exec`.
    pub allow_shell: bool,
    /// Optional directory prepended to `PATH` for `exec` commands (for mock `sudo`/`lsattr`/`sshd` in tests).
    pub exec_path_prefix: Option<PathBuf>,
}

impl Options {
    pub fn new(root: impl Into<PathBuf>, authorized: Vec<PublicKey>) -> Self {
        Self {
            root: root.into(),
            authorized,
            password: None,
            host_key: None,
            bind: "127.0.0.1:0".parse().unwrap(),
            max_read: Some(32 * 1024),
            allow_exec: false,
            allow_shell: false,
            exec_path_prefix: None,
        }
    }
}

/// A running server; stops when dropped.
pub struct TestServer {
    pub addr: SocketAddr,
    pub host_key: PublicKey,
    stop: Option<oneshot::Sender<()>>,
}

impl TestServer {
    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    /// A known_hosts line for this server, e.g. `[127.0.0.1]:2222 ssh-ed25519 AAAA…`.
    pub fn known_hosts_line(&self) -> String {
        let key = self.host_key.to_openssh().unwrap_or_default();
        let host = if self.addr.port() == 22 {
            self.addr.ip().to_string()
        } else {
            format!("[{}]:{}", self.addr.ip(), self.addr.port())
        };
        format!("{host} {key}")
    }
}

impl Drop for TestServer {
    fn drop(&mut self) {
        if let Some(tx) = self.stop.take() {
            let _ = tx.send(());
        }
    }
}

/// Starts listening and serving in the background.
pub async fn start(opts: Options) -> io::Result<TestServer> {
    let host_priv = match opts.host_key {
        Some(k) => k,
        None => {
            PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).map_err(io::Error::other)?
        }
    };
    let host_key = host_priv.public_key().clone();
    let config = Arc::new(server::Config {
        keys: vec![host_priv],
        auth_rejection_time: Duration::from_millis(50),
        auth_rejection_time_initial: Some(Duration::ZERO),
        inactivity_timeout: None,
        ..Default::default()
    });
    let listener = TcpListener::bind(opts.bind).await?;
    let addr = listener.local_addr()?;
    let shared = Arc::new(Shared {
        root: fs::canonicalize(&opts.root)?,
        authorized: opts.authorized,
        password: opts.password,
        max_read: opts.max_read,
        allow_exec: opts.allow_exec,
        allow_shell: opts.allow_shell,
        exec_path_prefix: opts.exec_path_prefix,
    });
    let (stop, mut stopped) = oneshot::channel::<()>();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = &mut stopped => break,
                res = listener.accept() => {
                    let Ok((sock, _)) = res else { break };
                    let handler = Conn { shared: shared.clone(), channels: HashMap::new() };
                    let cfg = config.clone();
                    tokio::spawn(async move {
                        if let Ok(session) = server::run_stream(cfg, sock, handler).await {
                            let _ = session.await;
                        }
                    });
                }
            }
        }
    });
    Ok(TestServer {
        addr,
        host_key,
        stop: Some(stop),
    })
}

struct Shared {
    root: PathBuf,
    authorized: Vec<PublicKey>,
    password: Option<String>,
    max_read: Option<usize>,
    allow_exec: bool,
    allow_shell: bool,
    exec_path_prefix: Option<PathBuf>,
}

struct Conn {
    shared: Arc<Shared>,
    channels: HashMap<ChannelId, Channel<Msg>>,
}

impl server::Handler for Conn {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        _user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        let mut ok = self
            .shared
            .authorized
            .iter()
            .any(|k| k.key_data() == key.public_key.key_data());
        if !ok {
            let ak_path = self.shared.root.join(".ssh").join("authorized_keys");
            if let Ok(text) = fs::read_to_string(&ak_path) {
                for line in text.lines() {
                    let trimmed = line.trim();
                    if trimmed.is_empty() || trimmed.starts_with('#') {
                        continue;
                    }
                    if let Ok(parsed) = PublicKey::from_openssh(trimmed)
                        && parsed.key_data() == key.public_key.key_data()
                    {
                        ok = true;
                        break;
                    }
                }
            }
        }
        Ok(if ok { Auth::Accept } else { Auth::reject() })
    }

    async fn auth_password(&mut self, _user: &str, password: &str) -> Result<Auth, Self::Error> {
        let ok = self
            .shared
            .password
            .as_deref()
            .is_some_and(|expected| expected == password);
        Ok(if ok { Auth::Accept } else { Auth::reject() })
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.channels.insert(channel.id(), channel);
        reply.accept().await;
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        _term: &str,
        _col_width: u32,
        _row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        _modes: &[(russh::Pty, u32)],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        // A PTY is only meaningful for the interactive shell (and for an
        // `exec` command the client wraps in one); accept it when either is on.
        if self.shared.allow_shell || self.shared.allow_exec {
            let _ = session.channel_success(channel);
        } else {
            let _ = session.channel_failure(channel);
        }
        Ok(())
    }

    async fn env_request(
        &mut self,
        channel: ChannelId,
        _variable_name: &str,
        _variable_value: &str,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        // Accepted and ignored: the shell always runs with HOME=root.
        if self.shared.allow_shell {
            let _ = session.channel_success(channel);
        } else {
            let _ = session.channel_failure(channel);
        }
        Ok(())
    }

    async fn window_change_request(
        &mut self,
        channel: ChannelId,
        _col_width: u32,
        _row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        if self.shared.allow_shell {
            let _ = session.channel_success(channel);
        } else {
            let _ = session.channel_failure(channel);
        }
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        if !self.shared.allow_shell {
            let _ = session.channel_failure(channel);
            return Ok(());
        }
        let Some(ch) = self.channels.remove(&channel) else {
            let _ = session.channel_failure(channel);
            return Ok(());
        };
        let _ = session.channel_success(channel);
        let root = self.shared.root.clone();
        tokio::spawn(run_shell(ch, root));
        Ok(())
    }

    async fn subsystem_request(
        &mut self,
        channel: ChannelId,
        name: &str,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        match (name, self.channels.remove(&channel)) {
            ("sftp", Some(ch)) => {
                let _ = session.channel_success(channel);
                let sftp = Sftp {
                    shared: self.shared.clone(),
                    handles: HashMap::new(),
                    next: 0,
                };
                russh_sftp::server::run(ch.into_stream(), sftp).await;
            }
            _ => {
                let _ = session.channel_failure(channel);
            }
        }
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        if !self.shared.allow_exec {
            // testsshd is SFTP-only by default; reject exec requests cleanly instead of hanging.
            let _ = session.channel_failure(channel);
            return Ok(());
        }
        let Some(mut ch) = self.channels.remove(&channel) else {
            let _ = session.channel_failure(channel);
            return Ok(());
        };
        let _ = session.channel_success(channel);
        let cmd_str = String::from_utf8_lossy(data).to_string();
        let home = self.shared.root.clone();
        let path_prefix = self.shared.exec_path_prefix.clone();
        tokio::spawn(async move {
            use std::process::Stdio;
            use tokio::io::{AsyncReadExt, AsyncWriteExt};

            let mut cmd = tokio::process::Command::new("sh");
            cmd.arg("-c")
                .arg(&cmd_str)
                .current_dir(&home)
                .env("HOME", &home)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            if let Some(prefix) = path_prefix {
                let mut paths = vec![prefix];
                if let Some(existing) = std::env::var_os("PATH") {
                    paths.extend(std::env::split_paths(&existing));
                }
                if let Ok(joined) = std::env::join_paths(paths) {
                    cmd.env("PATH", joined);
                }
            }
            let Ok(mut child) = cmd.spawn() else {
                let _ = ch.extended_data(1, &b"failed to spawn sh\n"[..]).await;
                let _ = ch.exit_status(127).await;
                let _ = ch.eof().await;
                let _ = ch.close().await;
                return;
            };

            let mut child_stdin = child.stdin.take();
            let mut child_stdout = child.stdout.take().unwrap();
            let mut child_stderr = child.stderr.take().unwrap();

            let stdout_task = tokio::spawn(async move {
                let mut buf = Vec::new();
                let _ = child_stdout.read_to_end(&mut buf).await;
                buf
            });
            let stderr_task = tokio::spawn(async move {
                let mut buf = Vec::new();
                let _ = child_stderr.read_to_end(&mut buf).await;
                buf
            });

            let status = loop {
                tokio::select! {
                    res = child.wait() => {
                        break res.ok().and_then(|s| s.code()).unwrap_or(1) as u32;
                    }
                    msg = ch.wait(), if child_stdin.is_some() => {
                        match msg {
                            Some(russh::ChannelMsg::Data { data }) => {
                                if let Some(ref mut sin) = child_stdin
                                    && sin.write_all(&data).await.is_err()
                                {
                                    child_stdin = None;
                                }
                            }
                            Some(russh::ChannelMsg::Eof) | Some(russh::ChannelMsg::Close) | None => {
                                child_stdin = None;
                            }
                            _ => {}
                        }
                    }
                }
            };
            drop(child_stdin);
            let out = stdout_task.await.unwrap_or_default();
            let err = stderr_task.await.unwrap_or_default();
            if !out.is_empty() {
                let _ = ch.data(&out[..]).await;
            }
            if !err.is_empty() {
                let _ = ch.extended_data(1, &err[..]).await;
            }
            let _ = ch.exit_status(status).await;
            let _ = ch.eof().await;
            let _ = ch.close().await;
        });
        Ok(())
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host: &str,
        port: u32,
        _oa: &str,
        _op: u32,
        reply: ChannelOpenHandle,
        _s: &mut Session,
    ) -> Result<(), Self::Error> {
        let Ok(mut tcp) = TcpStream::connect((host, port as u16)).await else {
            reply.reject(russh::ChannelOpenFailure::ConnectFailed).await;
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            let mut ch = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut ch, &mut tcp).await;
        });
        Ok(())
    }
}

/// Banner + prompt sent when an interactive shell opens. Tests wait for the
/// banner text before typing, the way a person waits for a prompt.
pub const SHELL_BANNER: &str = "termaxal-testsshd ready\r\n$ ";

/// One editing action decoded from raw terminal input bytes.
#[derive(Debug, PartialEq, Eq)]
enum ShellInput {
    /// Printable bytes to append to the line (already echoed by the caller).
    Text(Vec<u8>),
    Backspace,
    /// A submitted line, snapshotted at the Enter key so several lines
    /// arriving in one chunk (a paste) stay separate commands.
    Enter(String),
    Interrupt,
    Eof,
}

/// Minimal terminal line discipline: printable bytes accumulate, escape
/// sequences (cursor keys, device replies, focus reports) are skipped, and
/// the usual control keys edit or submit the line. State survives chunk
/// boundaries, since a sequence can be split across channel messages.
#[derive(Default)]
struct LineEditor {
    line: Vec<u8>,
    /// Inside an escape sequence: 0 = normal, 1 = saw ESC, 2 = CSI body,
    /// 3 = string body (OSC/DCS/APC, ended by BEL or ST), 4 = saw ESC in one.
    escape: u8,
    /// Previous byte was CR, so a following LF is the same Enter.
    saw_cr: bool,
}

impl LineEditor {
    /// Feeds one input chunk; returns the actions to perform, in order.
    /// `Text` actions carry the bytes to echo.
    fn feed(&mut self, data: &[u8]) -> Vec<ShellInput> {
        let mut actions = Vec::new();
        let mut text: Vec<u8> = Vec::new();
        let flush = |text: &mut Vec<u8>, actions: &mut Vec<ShellInput>| {
            if !text.is_empty() {
                actions.push(ShellInput::Text(std::mem::take(text)));
            }
        };
        for &b in data {
            match self.escape {
                1 => {
                    // ESC [ is CSI; ESC ] / P / _ open a string sequence;
                    // anything else is Alt+key and is dropped with the ESC.
                    self.escape = match b {
                        b'[' => 2,
                        b']' | b'P' | b'_' => 3,
                        _ => 0,
                    };
                    continue;
                }
                2 => {
                    // CSI ends at a final byte 0x40..=0x7e.
                    if (0x40..=0x7e).contains(&b) {
                        self.escape = 0;
                    }
                    continue;
                }
                3 => {
                    if b == 0x07 {
                        self.escape = 0;
                    } else if b == 0x1b {
                        self.escape = 4;
                    }
                    continue;
                }
                4 => {
                    // ST is ESC backslash; anything else starts a new escape.
                    self.escape = if b == b'\\' { 0 } else { 1 };
                    continue;
                }
                _ => {}
            }
            if self.saw_cr {
                self.saw_cr = false;
                if b == b'\n' {
                    continue;
                }
            }
            match b {
                0x1b => self.escape = 1,
                b'\r' => {
                    self.saw_cr = true;
                    flush(&mut text, &mut actions);
                    actions.push(ShellInput::Enter(self.take_line()));
                }
                b'\n' => {
                    flush(&mut text, &mut actions);
                    actions.push(ShellInput::Enter(self.take_line()));
                }
                0x7f | 0x08 => {
                    flush(&mut text, &mut actions);
                    if self.line.pop().is_some() {
                        actions.push(ShellInput::Backspace);
                    }
                }
                0x03 => {
                    flush(&mut text, &mut actions);
                    self.line.clear();
                    actions.push(ShellInput::Interrupt);
                }
                0x04 => {
                    flush(&mut text, &mut actions);
                    if self.line.is_empty() {
                        actions.push(ShellInput::Eof);
                    }
                }
                0x09 => {
                    // Tab: keep it simple, insert spaces (no completion).
                    for _ in 0..4 {
                        self.line.push(b' ');
                        text.push(b' ');
                    }
                }
                0x20..=0x7e | 0x80..=0xff => {
                    self.line.push(b);
                    text.push(b);
                }
                _ => {}
            }
        }
        flush(&mut text, &mut actions);
        actions
    }

    fn take_line(&mut self) -> String {
        String::from_utf8_lossy(&std::mem::take(&mut self.line))
            .trim()
            .to_string()
    }
}

/// Converts LF line endings to CRLF for a PTY, without doubling existing CRs.
fn to_crlf(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len() + 16);
    let mut prev = 0u8;
    for &b in bytes {
        if b == b'\n' && prev != b'\r' {
            out.push(b'\r');
        }
        out.push(b);
        prev = b;
    }
    out
}

/// Runs one interactive shell channel until `exit`, Ctrl-D, or disconnect.
async fn run_shell(mut ch: Channel<Msg>, root: PathBuf) {
    if ch.data(SHELL_BANNER.as_bytes()).await.is_err() {
        return;
    }
    let mut editor = LineEditor::default();
    while let Some(msg) = ch.wait().await {
        let data = match msg {
            russh::ChannelMsg::Data { data } => data,
            russh::ChannelMsg::Eof | russh::ChannelMsg::Close => break,
            _ => continue,
        };
        for action in editor.feed(&data) {
            match action {
                ShellInput::Text(bytes) => {
                    if ch.data(&bytes[..]).await.is_err() {
                        return;
                    }
                }
                ShellInput::Backspace => {
                    if ch.data(&b"\x08 \x08"[..]).await.is_err() {
                        return;
                    }
                }
                ShellInput::Interrupt => {
                    if ch.data(&b"^C\r\n$ "[..]).await.is_err() {
                        return;
                    }
                }
                ShellInput::Eof => {
                    let _ = ch.data(&b"logout\r\n"[..]).await;
                    let _ = ch.eof().await;
                    let _ = ch.close().await;
                    return;
                }
                ShellInput::Enter(line) => {
                    if ch.data(&b"\r\n"[..]).await.is_err() {
                        return;
                    }
                    if line == "exit" || line == "logout" {
                        let _ = ch.data(&b"logout\r\n"[..]).await;
                        let _ = ch.exit_status(0).await;
                        let _ = ch.eof().await;
                        let _ = ch.close().await;
                        return;
                    }
                    if !line.is_empty() {
                        let output = tokio::time::timeout(
                            Duration::from_secs(15),
                            tokio::process::Command::new("sh")
                                .arg("-c")
                                .arg(&line)
                                .current_dir(&root)
                                .env("HOME", &root)
                                .stdin(std::process::Stdio::null())
                                .output(),
                        )
                        .await;
                        let bytes = match output {
                            Ok(Ok(out)) => {
                                let mut v = to_crlf(&out.stdout);
                                v.extend(to_crlf(&out.stderr));
                                v
                            }
                            Ok(Err(e)) => format!("failed to run command: {e}\r\n").into_bytes(),
                            Err(_) => b"command timed out\r\n".to_vec(),
                        };
                        if !bytes.is_empty() && ch.data(&bytes[..]).await.is_err() {
                            return;
                        }
                    }
                    if ch.data(&b"$ "[..]).await.is_err() {
                        return;
                    }
                }
            }
        }
    }
}

enum Open {
    File(fs::File),
    Dir(Option<Vec<File>>),
}

struct Sftp {
    shared: Arc<Shared>,
    handles: HashMap<String, Open>,
    next: u64,
}

fn status_of(e: &io::Error) -> StatusReply {
    let code = match e.kind() {
        io::ErrorKind::NotFound => StatusCode::NoSuchFile,
        io::ErrorKind::PermissionDenied => StatusCode::PermissionDenied,
        _ => StatusCode::Failure,
    };
    code.with_message(e.to_string())
}

fn err(e: io::Error) -> StatusReply {
    status_of(&e)
}

fn ok(id: u32) -> Status {
    Status {
        id,
        status_code: StatusCode::Ok,
        error_message: "Ok".into(),
        language_tag: "en-US".into(),
    }
}

fn unix(t: io::Result<SystemTime>) -> Option<u32> {
    t.ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as u32)
}

/// Attributes as an SFTP server reports them (lstat-style for `meta` from
/// `symlink_metadata`: links are links).
fn attrs_of(meta: &fs::Metadata) -> FileAttributes {
    #[cfg(unix)]
    let (mode, uid, gid) = {
        use std::os::unix::fs::MetadataExt;
        (meta.mode(), Some(meta.uid()), Some(meta.gid()))
    };
    #[cfg(not(unix))]
    let (mode, uid, gid) = {
        let ft = meta.file_type();
        use russh_sftp::protocol::FileMode;
        let kind = if ft.is_symlink() {
            FileMode::LNK.bits()
        } else if ft.is_dir() {
            FileMode::DIR.bits()
        } else {
            FileMode::REG.bits()
        };
        (
            kind | if meta.permissions().readonly() {
                0o555
            } else {
                0o755
            },
            None,
            None,
        )
    };
    FileAttributes {
        size: Some(meta.len()),
        uid,
        gid,
        user: None,
        group: None,
        permissions: Some(mode),
        atime: unix(meta.accessed()),
        mtime: unix(meta.modified()),
    }
}

impl Sftp {
    /// The real path for a client path (relative paths start at `/`, the root).
    fn real(&self, path: &str) -> PathBuf {
        let mut out = self.shared.root.clone();
        for part in virtual_parts(path) {
            out.push(part);
        }
        out
    }

    fn handle(&mut self, open: Open) -> String {
        self.next += 1;
        let h = format!("h{}", self.next);
        self.handles.insert(h.clone(), open);
        h
    }

    fn file(&mut self, handle: &str) -> Result<&mut fs::File, StatusReply> {
        match self.handles.get_mut(handle) {
            Some(Open::File(f)) => Ok(f),
            _ => Err(StatusCode::Failure.with_message("invalid handle")),
        }
    }
}

/// Normalized components of a client path; `..` never climbs above `/`.
fn virtual_parts(path: &str) -> Vec<&str> {
    let mut parts: Vec<&str> = Vec::new();
    for p in path.split('/') {
        match p {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            p => parts.push(p),
        }
    }
    parts
}

fn apply_attrs(path: &Path, attrs: &FileAttributes) -> io::Result<()> {
    if let Some(mode) = attrs.permissions {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(path, fs::Permissions::from_mode(mode & 0o7777))?;
        }
        #[cfg(not(unix))]
        {
            let mut p = fs::metadata(path)?.permissions();
            p.set_readonly(mode & 0o200 == 0);
            fs::set_permissions(path, p)?;
        }
    }
    if let Some(mtime) = attrs.mtime {
        let f = fs::OpenOptions::new()
            .write(!path.is_dir())
            .read(true)
            .open(path)?;
        let at = UNIX_EPOCH + Duration::from_secs(attrs.atime.unwrap_or(mtime) as u64);
        let mt = UNIX_EPOCH + Duration::from_secs(mtime as u64);
        f.set_times(fs::FileTimes::new().set_accessed(at).set_modified(mt))?;
    }
    if let Some(size) = attrs.size
        && path.is_file()
    {
        fs::OpenOptions::new()
            .write(true)
            .open(path)?
            .set_len(size)?;
    }
    Ok(())
}

impl russh_sftp::server::Handler for Sftp {
    type Error = StatusReply;

    fn unimplemented(&self) -> Self::Error {
        StatusReply::new(StatusCode::OpUnsupported)
    }

    async fn init(
        &mut self,
        _version: u32,
        _ext: HashMap<String, String>,
    ) -> Result<Version, Self::Error> {
        Ok(Version::new())
    }

    async fn realpath(&mut self, id: u32, path: String) -> Result<Name, Self::Error> {
        let p = format!("/{}", virtual_parts(&path).join("/"));
        Ok(Name {
            id,
            files: vec![File::dummy(p)],
        })
    }

    async fn open(
        &mut self,
        id: u32,
        filename: String,
        flags: OpenFlags,
        attrs: FileAttributes,
    ) -> Result<Handle, Self::Error> {
        let path = self.real(&filename);
        let opts: fs::OpenOptions = flags.into();
        let existed = path.exists();
        let f = opts.open(&path).map_err(err)?;
        if !existed && attrs.permissions.is_some() {
            let _ = apply_attrs(
                &path,
                &FileAttributes {
                    permissions: attrs.permissions,
                    ..Default::default()
                },
            );
        }
        Ok(Handle {
            id,
            handle: self.handle(Open::File(f)),
        })
    }

    async fn close(&mut self, id: u32, handle: String) -> Result<Status, Self::Error> {
        self.handles.remove(&handle);
        Ok(ok(id))
    }

    async fn read(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        len: u32,
    ) -> Result<Data, Self::Error> {
        let cap = self.shared.max_read.unwrap_or(usize::MAX);
        let f = self.file(&handle)?;
        f.seek(SeekFrom::Start(offset)).map_err(err)?;
        let mut buf = vec![0u8; (len as usize).min(cap)];
        let n = f.read(&mut buf).map_err(err)?;
        if n == 0 && !buf.is_empty() {
            return Err(StatusReply::new(StatusCode::Eof));
        }
        buf.truncate(n);
        Ok(Data { id, data: buf })
    }

    async fn write(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<Status, Self::Error> {
        let f = self.file(&handle)?;
        f.seek(SeekFrom::Start(offset)).map_err(err)?;
        f.write_all(&data).map_err(err)?;
        Ok(ok(id))
    }

    async fn lstat(&mut self, id: u32, path: String) -> Result<Attrs, Self::Error> {
        let meta = fs::symlink_metadata(self.real(&path)).map_err(err)?;
        Ok(Attrs {
            id,
            attrs: attrs_of(&meta),
        })
    }

    async fn stat(&mut self, id: u32, path: String) -> Result<Attrs, Self::Error> {
        let meta = fs::metadata(self.real(&path)).map_err(err)?;
        Ok(Attrs {
            id,
            attrs: attrs_of(&meta),
        })
    }

    async fn fstat(&mut self, id: u32, handle: String) -> Result<Attrs, Self::Error> {
        let meta = self.file(&handle)?.metadata().map_err(err)?;
        Ok(Attrs {
            id,
            attrs: attrs_of(&meta),
        })
    }

    async fn setstat(
        &mut self,
        id: u32,
        path: String,
        attrs: FileAttributes,
    ) -> Result<Status, Self::Error> {
        apply_attrs(&self.real(&path), &attrs).map_err(err)?;
        Ok(ok(id))
    }

    async fn fsetstat(
        &mut self,
        id: u32,
        handle: String,
        attrs: FileAttributes,
    ) -> Result<Status, Self::Error> {
        let f = self.file(&handle)?;
        if let Some(size) = attrs.size {
            f.set_len(size).map_err(err)?;
        }
        if let Some(mtime) = attrs.mtime {
            let at = UNIX_EPOCH + Duration::from_secs(attrs.atime.unwrap_or(mtime) as u64);
            let mt = UNIX_EPOCH + Duration::from_secs(mtime as u64);
            f.set_times(fs::FileTimes::new().set_accessed(at).set_modified(mt))
                .map_err(err)?;
        }
        Ok(ok(id))
    }

    async fn opendir(&mut self, id: u32, path: String) -> Result<Handle, Self::Error> {
        let dir = self.real(&path);
        let mut files = vec![];
        for name in [".", ".."] {
            if let Ok(meta) = fs::metadata(if name == "." {
                dir.clone()
            } else {
                dir.join("..")
            }) {
                files.push(File::new(name, attrs_of(&meta)));
            }
        }
        for entry in fs::read_dir(&dir).map_err(err)? {
            let entry = entry.map_err(err)?;
            let meta = fs::symlink_metadata(entry.path()).map_err(err)?;
            files.push(File::new(
                entry.file_name().to_string_lossy(),
                attrs_of(&meta),
            ));
        }
        Ok(Handle {
            id,
            handle: self.handle(Open::Dir(Some(files))),
        })
    }

    async fn readdir(&mut self, id: u32, handle: String) -> Result<Name, Self::Error> {
        match self.handles.get_mut(&handle) {
            Some(Open::Dir(files)) => match files.take() {
                Some(files) if !files.is_empty() => Ok(Name { id, files }),
                _ => Err(StatusReply::new(StatusCode::Eof)),
            },
            _ => Err(StatusCode::Failure.with_message("invalid handle")),
        }
    }

    async fn remove(&mut self, id: u32, filename: String) -> Result<Status, Self::Error> {
        let path = self.real(&filename);
        if fs::symlink_metadata(&path).map_err(err)?.is_dir() {
            return Err(StatusCode::Failure.with_message("is a directory"));
        }
        fs::remove_file(path).map_err(err)?;
        Ok(ok(id))
    }

    async fn mkdir(
        &mut self,
        id: u32,
        path: String,
        attrs: FileAttributes,
    ) -> Result<Status, Self::Error> {
        let p = self.real(&path);
        fs::create_dir(&p).map_err(err)?;
        if attrs.permissions.is_some() {
            let _ = apply_attrs(
                &p,
                &FileAttributes {
                    permissions: attrs.permissions,
                    ..Default::default()
                },
            );
        }
        Ok(ok(id))
    }

    async fn rmdir(&mut self, id: u32, path: String) -> Result<Status, Self::Error> {
        fs::remove_dir(self.real(&path)).map_err(err)?;
        Ok(ok(id))
    }

    async fn rename(
        &mut self,
        id: u32,
        oldpath: String,
        newpath: String,
    ) -> Result<Status, Self::Error> {
        let (from, to) = (self.real(&oldpath), self.real(&newpath));
        // SFTP v3 (and OpenSSH without posix-rename): never replace an existing target.
        if fs::symlink_metadata(&to).is_ok() {
            return Err(StatusCode::Failure.with_message("target exists"));
        }
        fs::rename(from, to).map_err(err)?;
        Ok(ok(id))
    }

    async fn readlink(&mut self, id: u32, path: String) -> Result<Name, Self::Error> {
        let target = fs::read_link(self.real(&path)).map_err(err)?;
        Ok(Name {
            id,
            files: vec![File::dummy(target.to_string_lossy())],
        })
    }

    async fn symlink(
        &mut self,
        id: u32,
        linkpath: String,
        targetpath: String,
    ) -> Result<Status, Self::Error> {
        #[cfg(unix)]
        std::os::unix::fs::symlink(&targetpath, self.real(&linkpath)).map_err(err)?;
        #[cfg(not(unix))]
        {
            let _ = (id, linkpath, targetpath);
            return Err(StatusReply::new(StatusCode::OpUnsupported));
        }
        Ok(ok(id))
    }
}

/// Reads an OpenSSH private key, or creates and saves a new Ed25519 one.
pub fn load_or_create_key(path: &Path) -> anyhow::Result<PrivateKey> {
    if path.exists() {
        return Ok(PrivateKey::read_openssh_file(path)?);
    }
    let key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519)?;
    key.write_openssh_file(path, russh::keys::ssh_key::LineEnding::LF)?;
    Ok(key)
}

#[cfg(test)]
mod tests {
    use super::{LineEditor, ShellInput, to_crlf, virtual_parts};

    #[test]
    fn paths_stay_in_the_root() {
        assert_eq!(virtual_parts("/a/./b/../c"), ["a", "c"]);
        assert_eq!(virtual_parts("../../etc/passwd"), ["etc", "passwd"]);
        assert!(virtual_parts("/").is_empty());
        assert!(virtual_parts(".").is_empty());
    }

    #[test]
    fn shell_line_editor_echoes_and_submits() {
        let mut ed = LineEditor::default();
        assert_eq!(
            ed.feed(b"echo hi\r\n"),
            [
                ShellInput::Text(b"echo hi".to_vec()),
                ShellInput::Enter("echo hi".into())
            ]
        );
    }

    #[test]
    fn shell_line_editor_edits_and_skips_escapes() {
        let mut ed = LineEditor::default();
        // Typo corrected with backspace; a cursor-key sequence and a device
        // reply split across chunks must not reach the line.
        ed.feed(b"ecoh\x7f\x7f");
        ed.feed(b"ho \x1b[");
        let actions = ed.feed(b"A\x1b[?62c\x1b]11;rgb:0000/0000/0000\x07ok\n");
        assert!(actions.contains(&ShellInput::Enter("echo ok".into())));
    }

    #[test]
    fn shell_line_editor_interrupt_and_eof() {
        let mut ed = LineEditor::default();
        assert_eq!(
            ed.feed(b"junk\x03"),
            [ShellInput::Text(b"junk".to_vec()), ShellInput::Interrupt]
        );
        assert_eq!(ed.feed(b"\x04"), [ShellInput::Eof]);
    }

    #[test]
    fn shell_line_editor_keeps_pasted_lines_separate() {
        let mut ed = LineEditor::default();
        let actions = ed.feed(b"echo one\nexit\n");
        assert!(actions.contains(&ShellInput::Enter("echo one".into())));
        assert!(actions.contains(&ShellInput::Enter("exit".into())));
    }

    #[test]
    fn shell_output_uses_crlf() {
        assert_eq!(to_crlf(b"a\nb\r\nc"), b"a\r\nb\r\nc");
    }
}
